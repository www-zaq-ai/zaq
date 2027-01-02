defmodule ZaqWeb.Components.ExtensionUITest do
  use ZaqWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures
  import Zaq.TimezoneTestHelpers, only: [stub_system_timezone: 1]

  alias Zaq.Accounts
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.ActionProtocol
  alias Zaq.Engine.Extension.Rpc.Gateway.V1

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    GatewayHello,
    UiArgument,
    UiBinding,
    UiContent,
    UiControl,
    UiDeclaration,
    UiDiscover,
    UiManifest,
    UiManifestInvalidated,
    UiNode,
    UiOutcome,
    UiProvider,
    UiRegion,
    UiRender,
    UiReply,
    UiRuleMessage,
    UiTarget,
    UiValue,
    UiVersionedKey,
    UiView
  }

  alias Zaq.ExtensionGateway
  alias Zaq.ExtensionGateway.Rust
  alias Zaq.Repo
  alias Zaq.System, as: SystemSettings
  alias Zaq.System.Actions.WriteSetting
  alias Zaq.System.Config, as: SystemConfig
  alias Zaq.TestSupport.HistoryBrowser
  alias ZaqWeb.Components.ExtensionUI.{Host, Placements, Renderer}
  alias ZaqWeb.Components.IconRegistry

  @inventory "checkpoint.inventory-b"
  @licensing "gateway.licensing"
  @browser_runner "test/e2e/support/extension-ui-browser.cjs"

  defmodule Surface do
    use ZaqWeb, :live_view

    @impl true
    def mount(_params, session, socket) do
      if connected?(socket),
        do: Phoenix.PubSub.subscribe(Zaq.PubSub, Extension.ui_catalog_topic())

      socket = assign(socket, session["assigns"])
      {:ok, Host.watch_action_catalog(socket, Enum.map(socket.assigns.mounts, & &1.id))}
    end

    @impl true
    def handle_info({:extension_ui_catalog_changed, server}, socket) do
      refresh_mounts(socket, server)
    end

    def handle_info({:bo_authorization_changed, _scope}, socket) do
      refresh_mounts(socket, nil)
    end

    defp refresh_mounts(socket, server) do
      for mount <- socket.assigns.mounts do
        send_update(Host, id: mount.id, catalog_changed: server)
      end

      {:noreply, socket}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        :for={mount <- @mounts}
        module={Host}
        id={mount.id}
        request={mount.request}
        current_user={@current_user}
        server={@server}
        stale_read_parameters={mount[:stale_read_parameters]}
      />
      """
    end
  end

  test "authorized result labels remain passive and survive a same-scope refresh", %{conn: conn} do
    {server, gateway} = start_native_outcome_peer()
    user = super_admin_fixture(%{must_change_password: false})

    request = %{
      surface: {:slot, "addons.content"},
      target: %UiTarget{provider_id: "native-test", destination: {:contribution_id, "content"}}
    }

    {:ok, view, _html} = render_surface(conn, server, user, [%{id: "native", request: request}])
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    origin = licensing_mutation_view()
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, origin}})
    render_async(view, 2_000)
    view |> element("#native button", "Fetch licenses") |> render_click()

    assert_receive {:gateway_ui_request, ^gateway, mutation_id, %{operation: {:interact, _}}},
                   2_000

    replacement = %{
      origin
      | view_revision: "result",
        nodes: [
          %UiNode{
            node_id: 1,
            renderer_key: "zaq.group.receipted",
            regions: [
              %UiRegion{name: "body", child_ids: [2]},
              %UiRegion{name: "results", child_ids: [3]}
            ]
          },
          %UiNode{
            node_id: 2,
            renderer_key: "zaq.display.text",
            content: %UiContent{text: "Ready"}
          },
          %UiNode{
            node_id: 3,
            renderer_key: "zaq.display.result-ref",
            content: %UiContent{label: "Dispatch 93", value: %UiValue{value: {:integer_value, 1}}}
          }
        ]
    }

    push_peer_reply(gateway, mutation_id, %UiReply{
      outcome: {:replacement, replacement},
      mutation_status: :MUTATION_STATUS_APPLIED,
      item_outcomes: [
        %UiOutcome{domain: :OUTCOME_DOMAIN_ITEM, ordinal: 1, item_status: :ITEM_STATUS_APPLIED}
      ]
    })

    render_async(view, 2_000)
    assert has_element?(view, "#native-outcomes li", "Dispatch 93")
    assert has_element?(view, "#native-outcomes li span", "Applied")
    refute has_element?(view, "#native-main-node-3")

    send(view.pid, {:extension_ui_catalog_changed, server})
    assert_receive {:gateway_ui_request, ^gateway, fresh_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, fresh_id, %UiReply{outcome: {:view, origin}})
    render_async(view, 2_000)
    assert has_element?(view, "#native-outcomes li", "Dispatch 93")
  end

  test "an opted-in stale read makes exactly one typed first-page request", %{conn: conn} do
    {server, gateway} = start_native_outcome_peer()
    user = super_admin_fixture(%{must_change_password: false})

    request = %{
      surface: {:slot, "addons.content"},
      target: %UiTarget{provider_id: "native-test", destination: {:contribution_id, "content"}}
    }

    parameters = [
      %UiArgument{id: "manual_selection", value: %UiValue{value: {:boolean_value, true}}}
    ]

    mount = %{id: "native", request: request, stale_read_parameters: parameters}
    {:ok, view, _html} = render_surface(conn, server, user, [mount])

    assert_receive {:gateway_ui_request, ^gateway, render_id,
                    %{operation: {:render, %{target: %{parameters: []}}}}},
                   2_000

    origin = licensing_mutation_view()
    [button] = origin.nodes
    read_view = %{origin | nodes: [%{button | control: %{button.control | action: :READ}}]}
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, read_view}})
    render_async(view, 2_000)

    view |> element("#native button", "Fetch licenses") |> render_click()
    assert_receive {:gateway_ui_request, ^gateway, read_id, %{operation: {:interact, _}}}, 2_000
    push_peer_reply(gateway, read_id, %UiReply{outcome: {:error_code, :ERROR_CODE_STALE}})

    assert_receive {:gateway_ui_request, ^gateway, fresh_id,
                    %{operation: {:render, %{target: %{parameters: ^parameters}}}}},
                   2_000

    push_peer_reply(gateway, fresh_id, %UiReply{outcome: {:error_code, :ERROR_CODE_STALE}})
    render_async(view, 2_000)
    refute_receive {:gateway_ui_request, ^gateway, _, %{operation: {:render, _}}}, 100
    refute has_element?(view, "#native button", "Fetch licenses")
  end

  test "an explicit native rejection notice replaces generic feedback without rearming a control",
       %{conn: conn} do
    {view, gateway, interaction_id} = submit_validation_form(conn)

    push_peer_reply(gateway, interaction_id, %UiReply{
      mutation_status: :MUTATION_STATUS_NOT_EXECUTED,
      outcome: {:ack, true},
      notice_content: %UiContent{tone: :ERROR, text: "Choose a different destination."}
    })

    html = render_async(view, 2_000)
    assert has_element?(view, "#validation-feedback", "Choose a different destination.")
    refute html =~ "The change was not submitted."
    assert has_element?(view, "#validation-main-node-1 button[disabled]")
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "native field errors stay inline and the host infers no range for an integer",
       %{conn: conn} do
    {view, gateway, interaction_id} = submit_validation_form(conn)

    fields =
      for {id, code, message} <- [
            {"count", :FIELD_CODE_INVALID, "This value is invalid."},
            {"secret", :FIELD_CODE_REQUIRED, "This field is required."}
          ] do
        %UiOutcome{
          domain: :OUTCOME_DOMAIN_FIELD,
          binding_id: id,
          field_code: code,
          field_message: message
        }
      end

    push_peer_reply(gateway, interaction_id, %UiReply{
      mutation_status: :MUTATION_STATUS_NOT_EXECUTED,
      outcome: {:validation_present, true},
      field_outcomes: fields
    })

    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, fresh_validation_view()}})
    html = render_async(view, 2_000)
    assert has_element?(view, "#validation-main-node-1 input[value='70000']")
    assert has_element?(view, ".zaq-field-error", "This value is invalid.")
    assert has_element?(view, ".zaq-field-error", "This field is required.")
    refute html =~ "Some values could not be submitted."
    refute html =~ "The change was not submitted."
    refute html =~ "sensitive-marker"
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "bound validation maps both renamed arguments only onto the submitted form", %{conn: conn} do
    {view, gateway, id} = submit_bound_form(conn)
    reject_bound(gateway, id, ["quantity", "ceiling"])
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, bound_view("fresh")}})
    html = render_async(view, 2_000)
    refute html =~ "Private diagnostic"
    refute html =~ "The change was not submitted."
    refute html =~ "Gateway content is temporarily unavailable."
    refute has_element?(view, "#validation-main-node-1 .zaq-field-error")
    assert has_element?(view, "#validation-main-node-5 input[value='70']")
    assert has_element?(view, "#validation-main-node-5 input[value='40']")
    assert has_element?(view, "#validation-main-node-6 + .zaq-field-error", "Check quantity.")
    assert has_element?(view, "#validation-main-node-7 + .zaq-field-error", "Check ceiling.")
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}

    next = submit_bound(view, gateway, "20")
    assert next != id
    reply_bound(gateway, next, 2, {:result_json, "{}"})
    assert render_async(view, 2_000) =~ "Changes applied."
    assert has_element?(view, "#validation-main-node-5 button[disabled]")
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  for {placement, path, host} <- [
        {:named_page, "/bo/extensions/validation/form", "extension-page-content"},
        {:configuration, "/bo/system-config?tab=ext.validation.settings",
         "system-configuration-extension"}
      ] do
    test "#{placement} refreshes its bound view on an external Action catalog change", %{
      conn: conn
    } do
      suspend_default_extension()
      {_server, gateway} = start_validation_peer(unquote(placement), :bound)
      user = super_admin_fixture(%{must_change_password: false})
      conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
      {:ok, view, _html} = live(conn, unquote(path))

      assert_receive {:gateway_ui_request, ^gateway, first, %{operation: {:render, _}}}, 2_000
      original = bound_view("original")
      push_peer_reply(gateway, first, %UiReply{outcome: {:view, original}})

      selector = "##{unquote(host)}-main-node-5 button"
      render_async(view, 2_000)
      assert has_element?(view, selector, "Submit")

      Phoenix.PubSub.broadcast(
        Zaq.PubSub,
        Extension.ui_bindings_topic(),
        {:extension_ui_bindings_changed, self()}
      )

      refute_receive {:gateway_ui_request, ^gateway, _, %{operation: {:render, _}}}

      advertise_bound(gateway, 2)

      assert_receive {:gateway_ui_request, ^gateway, refresh, %{operation: {:render, _}}}, 2_000
      assert refresh != first
      replacement = bound_view("refreshed")
      replacement = put_in(replacement.action_bindings.provider_catalog_revision, 2)

      replacement =
        update_in(replacement.nodes, fn nodes ->
          Enum.map(nodes, fn
            %{node_id: 8} = button -> put_in(button.content.label, "Refreshed submit")
            node -> node
          end)
        end)

      push_peer_reply(gateway, refresh, %UiReply{outcome: {:view, replacement}})
      render_async(view, 2_000)
      assert has_element?(view, selector, "Refreshed submit")
      refute_received {:gateway_ui_request, ^gateway, _, %{operation: {:discover, _}}}
      refute_received {:gateway_ui_request, ^gateway, _, %{operation: {:render, _}}}

      refute_received {:gateway_provider_frame, ^gateway,
                       %{payload: {:provider_action_request, _}}}
    end
  end

  test "a bound form checks only decorated rules before sending Action arguments", %{conn: conn} do
    wire = bound_view("limited")

    nodes =
      Enum.map(wire.nodes, fn
        %{node_id: id} = node when id in [6, 7] ->
          binding = %{
            node.binding
            | maximum: %UiValue{value: {:integer_value, 30}},
              rule_messages: [
                %UiRuleMessage{rule: :MAXIMUM, message: "Lower #{node.binding.id} & retry."}
              ]
          }

          %{node | binding: binding}

        node ->
          node
      end)

    {view, gateway} = mount_validation_form(conn, %{wire | nodes: nodes})
    send_bound_values(view, "70")
    html = render_async(view, 2_000)
    assert html =~ "Lower count &amp; retry."

    assert has_element?(
             view,
             "#validation-main-node-7 + .zaq-field-error",
             "Lower limit & retry."
           )

    refute has_element?(view, "#validation-main-node-1 .zaq-field-error")
    refute has_element?(view, "#validation-main-node-5 button[disabled]")
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "an unsent bound submission can be corrected on the same form", %{conn: conn} do
    wire = bound_view("correctable")
    maximum = %UiValue{value: {:integer_value, 30}}

    nodes =
      Enum.map(wire.nodes, fn
        %{node_id: 6} = node ->
          %{node | binding: %{node.binding | maximum: maximum, required: false}}

        node ->
          node
      end)

    {view, gateway} = mount_validation_form(conn, %{wire | nodes: nodes})
    send_bound_values(view, "70")
    assert render_async(view, 2_000) =~ "Some values could not be submitted."
    assert has_element?(view, "#validation-main-node-5 input[value='70']")
    refute has_element?(view, "#validation-main-node-5 button[disabled]")
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}

    # The field is optional in the form but required by the Action schema.
    send_bound_values(view, "")
    assert render_async(view, 2_000) =~ "Some values could not be submitted."
    refute has_element?(view, "#validation-main-node-5 button[disabled]")
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}

    id = submit_bound(view, gateway, "20")
    reply_bound(gateway, id, 1, {:result_json, "{}"})
    assert render_async(view, 2_000) =~ "Changes applied."
    assert has_element?(view, "#validation-main-node-5 button[disabled]")
    refute has_element?(view, "#validation-main-node-1 button[disabled]")
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "a bound host recovers after a catalog refresh left its main view unloaded", %{conn: conn} do
    {view, gateway} = mount_validation_form(conn, bound_view("before-withdrawal"))
    assert has_element?(view, "#validation-main-node-5 button", "Submit")

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      protocol_version: 1,
      request_id: Ecto.UUID.generate(),
      payload:
        {:gateway_action_catalog, %V1.GatewayActionCatalog{revision: 2, authoritative: true}}
    })

    assert_receive {:gateway_ui_request, ^gateway, failed, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, failed, %UiReply{outcome: {:error_code, :ERROR_CODE_UNAVAILABLE}})
    assert render_async(view, 2_000) =~ "Gateway content is temporarily unavailable."
    refute has_element?(view, "#validation-main-node-5 button")

    Phoenix.PubSub.broadcast(
      Zaq.PubSub,
      Extension.ui_bindings_topic(),
      {:extension_ui_bindings_changed, self()}
    )

    refute_receive {:gateway_ui_request, ^gateway, _, %{operation: {:render, _}}}

    advertise_bound(gateway, 3)
    assert_receive {:gateway_ui_request, ^gateway, restored, %{operation: {:render, _}}}, 2_000
    wire = put_in(bound_view("after-restoration").action_bindings.provider_catalog_revision, 3)
    push_peer_reply(gateway, restored, %UiReply{outcome: {:view, wire}})
    render_async(view, 2_000)
    assert has_element?(view, "#validation-main-node-5 button", "Submit")
    refute_received {:gateway_ui_request, ^gateway, _, %{operation: {:discover, _}}}
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "a pending rejection receipt delays only the recovery render", %{conn: conn} do
    {server, gateway} = start_validation_peer(:page, :bound)
    {view, ^gateway} = mount_peer_form(conn, server, gateway, bound_view("original"), nil)
    id = submit_bound(view, gateway, "70")
    writer = :sys.get_state(server).writer.pid

    hook = fn owner, event, _state ->
      if match?({:in, {:"$gen_call", _, {:ui_exchange, _, :render, _, _, _}}}, event),
        do: send(owner, :render_attempt)

      owner
    end

    :ok = :sys.install(server, {make_ref(), hook, self()})
    true = :erlang.suspend_process(writer)

    try do
      push_bound(gateway, id, 1, bound_failure(["quantity"]))
      assert_receive :render_attempt, 2_000
    after
      :erlang.resume_process(writer)
    end

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{request_id: ^id, payload: {:provider_action_receipt, _}}},
                   2_000

    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, bound_view("fresh")}})
    render_async(view, 2_000)
    assert has_element?(view, "#validation-main-node-6 + .zaq-field-error", "Check quantity.")
    refute has_element?(view, "#validation-main-node-5 button[disabled]")
    refute_received {:gateway_provider_frame, ^gateway, _}
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "an initial render retries local writer contention without sending duplicate renders", %{
    conn: conn
  } do
    {server, gateway} = start_validation_peer()
    user = super_admin_fixture(%{must_change_password: false})
    {:ok, context, _catalog} = Extension.ui_catalog(server: server)
    writer = :sys.get_state(server).writer.pid

    observe_render = fn owner, event, _state ->
      if match?({:in, {:"$gen_call", _, {:ui_exchange, _, :render, _, _, _}}}, event),
        do: send(owner, :render_attempt)

      owner
    end

    :ok = :sys.install(server, {make_ref(), observe_render, self()})
    true = :erlang.suspend_process(writer)

    {view, blocking_render} =
      try do
        blocking_render =
          Task.async(fn ->
            Extension.ui_exchange(context, :render, %UiRender{}, server: server)
          end)

        assert_receive :render_attempt, 2_000

        {:ok, view, _html} =
          render_surface(conn, server, user, [
            %{
              id: "validation",
              request: page("validation", "form")
            }
          ])

        assert_receive :render_attempt, 2_000
        {view, blocking_render}
      after
        :erlang.resume_process(writer)
      end

    assert_receive {:gateway_ui_request, ^gateway, blocking_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, blocking_id, %UiReply{outcome: {:view, validation_view()}})
    assert {:ok, _reply} = Task.await(blocking_render)

    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, validation_view()}})
    render_async(view, 2_000)
    assert has_element?(view, "#validation-main-node-1 button", "Submit")
    refute_received {:gateway_ui_request, ^gateway, _, %{operation: {:render, _}}}
  end

  test "revocation during the fresh bound render withholds both issues", %{conn: conn} do
    user = super_admin_fixture(%{must_change_password: false})
    {view, gateway} = mount_validation_form(conn, bound_view("original"), user)
    id = submit_bound(view, gateway, "70")
    reject_bound(gateway, id, ["quantity", "ceiling"])
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    assert {:ok, _} = Accounts.update_user(user, %{role_id: staff_fixture().role_id})
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, bound_view("fresh")}})
    html = render_async(view, 2_000)
    refute html =~ "Private diagnostic"
    refute html =~ "Check quantity."
    refute html =~ "Check ceiling."
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "an unmapped declared argument cannot fall back to a matching field name", %{conn: conn} do
    {view, gateway, id} = submit_bound_form(conn)
    reject_bound(gateway, id, ["quantity", "count"])
    html = render_async(view, 2_000)
    refute html =~ "Private diagnostic"
    refute html =~ "Check quantity."
    refute html =~ "Check count."
    assert has_element?(view, "#validation-main-node-5 button[disabled]")
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "a changed trigger cannot receive the earlier submission's errors or edits", %{conn: conn} do
    {view, gateway, id} = submit_bound_form(conn)
    reject_bound(gateway, id, ["quantity"])
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    wire = bound_view("changed")
    [a, b] = List.last(wire.action_bindings.triggers).arguments
    changed = [%{a | argument: b.argument}, %{b | argument: a.argument}]

    wire =
      update_in(
        wire.action_bindings.triggers,
        &List.update_at(&1, -1, fn t -> %{t | arguments: changed} end)
      )

    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, wire}})
    html = render_async(view, 2_000)
    refute html =~ "Check quantity."
    assert has_element?(view, "#validation-main-node-5 button[disabled]")
    refute_received {:gateway_provider_frame, ^gateway, %{payload: {:provider_action_request, _}}}
  end

  test "a rejected inline upload clears the file and keeps the Gateway field message", %{
    conn: conn
  } do
    {view, gateway} = mount_validation_form(conn, file_view("original"))
    form_id = "#validation-main-node-1"

    upload =
      file_input(view, form_id, upload_input_name(view, form_id), [
        %{name: "first.txt", content: "private"}
      ])

    assert render_upload(upload, "first.txt") =~ "first.txt"
    view |> form(form_id) |> put_submitter("#{form_id} button[type=submit]") |> render_submit()

    assert_receive {:gateway_ui_request, ^gateway, id,
                    %{operation: {:interact, %{submission: {:file_payload, _}}}}},
                   2_000

    issue = %UiOutcome{
      domain: :OUTCOME_DOMAIN_FIELD,
      binding_id: "attachment",
      field_code: :FIELD_CODE_INVALID,
      field_message: "Choose another attachment."
    }

    push_peer_reply(gateway, id, %{field_rejection() | field_outcomes: [issue]})
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, file_view("fresh")}})
    html = render_async(view, 2_000)
    refute html =~ "first.txt"
    refute html =~ "The change was not submitted."

    assert has_element?(
             view,
             "#validation-main-node-1-layout .zaq-field-error",
             "Choose another attachment."
           )

    assert has_element?(view, "#{form_id} button[type=submit][disabled]")
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "selected validation refreshes only the submitted scope before explicit correction", %{
    conn: conn
  } do
    {view, gateway, interaction_id} = submit_validation_form(conn)
    push_peer_reply(gateway, interaction_id, field_rejection())

    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, render}}},
                   2_000

    assert render.target.provider_id == "validation"
    refute inspect(render) =~ "sensitive-marker"
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, fresh_validation_view()}})
    html = render_async(view, 2_000)

    assert has_element?(
             view,
             "#validation-main-node-1 .zaq-field-error",
             "Use a different count."
           )

    assert has_element?(
             view,
             "#validation-main-node-1 .zaq-field-error",
             "Enter a new access value."
           )

    assert has_element?(view, "#validation-main-node-1 input[value='70000']")
    refute html =~ "sensitive-marker"
    refute html =~ "The change was not submitted."
    refute has_element?(view, "#validation-main-node-1 button[disabled]")
    refute_received {:gateway_ui_request, ^gateway, _, _}

    view
    |> form("#validation-main-node-1", %{
      fields: %{"2" => "2"},
      protected_secret: %{"3" => "changed"}
    })
    |> put_submitter("button[type=submit]")
    |> render_submit()

    assert_receive {:gateway_ui_request, ^gateway, corrected_id,
                    %{
                      operation:
                        {:interact,
                         %{control_handle: "fresh-submit", submission: {:values, values}}}
                    }},
                   2_000

    assert [%{id: "count", value: %{value: {:integer_value, 2}}}] = values.fields

    push_peer_reply(gateway, corrected_id, %UiReply{
      mutation_status: :MUTATION_STATUS_APPLIED,
      outcome: {:ack, true}
    })

    assert render_async(view, 2_000) =~ "Changes applied."
    refute has_element?(view, ".zaq-field-error")
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "a selected replacement notice uses the new control without a second render", %{conn: conn} do
    {view, gateway, interaction_id} = submit_validation_form(conn)

    push_peer_reply(gateway, interaction_id, %UiReply{
      mutation_status: :MUTATION_STATUS_NOT_EXECUTED,
      outcome: {:replacement, fresh_validation_view()},
      notice_content: %UiContent{tone: :ERROR, text: "Check the destination."}
    })

    html = render_async(view, 2_000)
    assert has_element?(view, "#validation-feedback", "Check the destination.")
    assert has_element?(view, "#validation-main-node-1 input[value='70000']")
    refute html =~ "sensitive-marker"
    refute html =~ "The change was not submitted."
    refute has_element?(view, "#validation-main-node-1 button[disabled]")
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "a denied recovery read withholds the previous fields and any validation detail", %{
    conn: conn
  } do
    {view, gateway, interaction_id} = submit_validation_form(conn)
    push_peer_reply(gateway, interaction_id, field_rejection())
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:error_code, :ERROR_CODE_DENIED}})
    html = render_async(view, 2_000)
    refute has_element?(view, "#validation-main-node-1")
    refute html =~ "Use a different count."
    refute html =~ "sensitive-marker"
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "a replacement reusing the spent control cannot recover the rejected submission", %{
    conn: conn
  } do
    {view, gateway, interaction_id} = submit_validation_form(conn)
    push_peer_reply(gateway, interaction_id, field_rejection())
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, validation_view()}})
    assert render_async(view, 2_000) =~ "The change was not submitted."
    assert has_element?(view, "#validation-main-node-1 button[disabled]")
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "declared limits report Gateway text together before any mutation", %{conn: conn} do
    [form, number, secret, submit] = validation_view().nodes

    number = %{
      number
      | binding: %{
          number.binding
          | maximum: %UiValue{value: {:integer_value, 12}},
            rule_messages: [%UiRuleMessage{rule: :MAXIMUM, message: "Use twelve or fewer."}]
        }
    }

    secret = %{
      secret
      | binding: %{
          secret.binding
          | min_utf8_bytes: 5,
            rule_messages: [%UiRuleMessage{rule: :MIN_UTF8_BYTES, message: "Use five bytes."}]
        }
    }

    {view, gateway} =
      mount_validation_form(conn, %{
        validation_view()
        | nodes: [form, number, secret, submit]
      })

    view
    |> form("#validation-main-node-1", %{fields: %{"2" => "13"}, protected_secret: %{"3" => "éé"}})
    |> put_submitter("button[type=submit]")
    |> render_submit()

    html = render_async(view, 2_000)
    assert has_element?(view, ".zaq-field-error", "Use twelve or fewer.")
    assert has_element?(view, ".zaq-field-error", "Use five bytes.")
    refute html =~ "éé"
    refute has_element?(view, "#validation-main-node-1 button[disabled]")
    refute_received {:gateway_ui_request, ^gateway, _, _}
  end

  test "provider field errors preserve ordinary edits and clear protected inputs", %{conn: conn} do
    {server, gateway} = start_validation_peer()
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "validation", request: page("validation", "form")}]
    {:ok, view, _html} = render_surface(conn, server, user, mounts)

    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, validation_view()}})
    render_async(view, 2_000)

    form_id = "#validation-main-node-1"
    password = "#{form_id} input[type=password]"
    marker = "synthetic-protected-é"

    log =
      capture_log(fn ->
        view
        |> form(form_id, %{fields: %{"2" => "-17"}, protected_secret: %{"3" => marker}})
        |> put_submitter("#{form_id} button[type=submit]")
        |> render_submit()

        assert_receive {:gateway_ui_request, ^gateway, interaction_id,
                        %{operation: {:interact, %{submission: {:values, values}}}}},
                       2_000

        assert [%{id: "count", value: %{value: {:integer_value, -17}}}] = values.fields
        assert [%{binding_id: "secret", data: ^marker}] = values.protected_text

        reject_protected_without_refresh(gateway, interaction_id)

        refute render_async(view, 2_000) =~ marker
      end)

    refute log =~ marker
    assert has_element?(view, "#{form_id} input[type=number][value='-17']")
    assert has_element?(view, "#{form_id} .zaq-field-error", "This value is invalid.")
    assert has_element?(view, "#{password}[id$='-value-1']")
    refute has_element?(view, "#{password}[value]:not([value=''])")
    assert has_element?(view, "#{form_id} button[type=submit][disabled]")
    refute has_element?(view, "#validation [role=status]", "Changes applied.")
  end

  test "Add-ons keeps an authorized mutation receipt while rediscovering its catalog", %{
    conn: conn
  } do
    suspend_default_extension()
    {runtime, gateway, manifest} = start_controlled_licensing_peer()
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    {:ok, addons, _html} = live(conn, "/bo/addons")

    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, licensing_mutation_view()}})
    render_async(addons, 2_000)

    addons |> element("#addons-extension-content button", "Fetch licenses") |> render_click()

    assert_receive {:gateway_ui_request, ^gateway, interaction_id,
                    %{operation: {:interact, _}, timeout_ms: timeout}}

    assert timeout in 1..30_000

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      protocol_version: 1,
      request_id: "catalog-change",
      payload: {:ui_manifest_invalidated, %UiManifestInvalidated{manifest_revision: "next"}}
    })

    assert_receive {:gateway_ui_request, ^gateway, discover_id, %{operation: {:discover, _}}}
    assert {:error, :unavailable} = Extension.ui_catalog(server: runtime)

    # Process the local catalog callback before we allow the held reply to complete.
    send(addons.pid, {:extension_ui_catalog_changed, runtime})
    _ = :sys.get_state(addons.pid)
    refute has_element?(addons, "#addons-extension-content button", "Fetch licenses")

    push_peer_reply(gateway, interaction_id, %UiReply{mutation_status: :MUTATION_STATUS_APPLIED})
    render_async(addons, 2_000)
    assert has_element?(addons, "#addons-extension-content [role=status]", "Changes applied.")
    refute_receive {:gateway_ui_request, ^gateway, _, %{operation: {:interact, _}}}, 100

    push_peer_reply(gateway, discover_id, %UiReply{
      outcome: {:manifest, %{manifest | manifest_revision: "next"}}
    })

    assert_receive {:gateway_ui_request, ^gateway, new_id, %{operation: {:render, _}}}, 2_000
    new_view = %{licensing_mutation_view() | manifest_revision: "next"}
    push_peer_reply(gateway, new_id, %UiReply{outcome: {:view, new_view}})
    render_async(addons, 2_000)
    assert has_element?(addons, "#addons-extension-content [role=status]", "Changes applied.")

    addons |> element("#addons-extension-content button", "Fetch licenses") |> render_click()
    assert_receive {:gateway_ui_request, ^gateway, revoked_id, %{operation: {:interact, _}}}

    staff = staff_fixture()
    assert {:ok, _} = Accounts.update_user(user, %{role_id: staff.role_id})
    push_peer_reply(gateway, revoked_id, %UiReply{mutation_status: :MUTATION_STATUS_APPLIED})
    render_async(addons, 2_000)
    refute has_element?(addons, "#addons-extension-content [role=status]", "Changes applied.")
    refute has_element?(addons, "#addons-extension-content button", "Fetch licenses")
  end

  test "an empty Fetch receipt refreshes Add-ons history without replaying the mutation", %{
    conn: conn
  } do
    suspend_default_extension()
    {_runtime, gateway, _manifest} = start_controlled_licensing_peer()
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    {:ok, addons, _html} = live(conn, "/bo/addons")

    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, licensing_mutation_view()}})
    render_async(addons, 2_000)

    addons |> element("#addons-extension-content button", "Fetch licenses") |> render_click()
    assert_receive {:gateway_ui_request, ^gateway, interaction_id, %{operation: {:interact, _}}}

    push_peer_reply(gateway, interaction_id, %UiReply{
      mutation_status: :MUTATION_STATUS_UNCHANGED,
      outcome: {:ack, true}
    })

    assert_receive {:gateway_ui_request, ^gateway, new_id, %{operation: {:render, _}}}, 2_000
    refreshed = %{licensing_mutation_view() | view_revision: "refreshed"}
    push_peer_reply(gateway, new_id, %UiReply{outcome: {:view, refreshed}})
    render_async(addons, 2_000)

    assert has_element?(
             addons,
             "#addons-extension-content [role=status]",
             "No changes were applied."
           )

    assert has_element?(
             addons,
             "#addons-extension-content button:not([disabled])",
             "Fetch licenses"
           )

    refute_receive {:gateway_ui_request, ^gateway, _, %{operation: {:interact, _}}}
  end

  test "Add-ons renders a Gateway setup contribution and replaces it on catalog invalidation", %{
    conn: conn
  } do
    suspend_default_extension()
    slot = %UiVersionedKey{key: "addons.content", version: 1}
    offers = %UiDiscover{slots: [slot], renderer_offers: Renderer.offers()}
    notice = %UiDeclaration{id: "setup", role: :DECLARATION_ROLE_CONTRIBUTION, slot: slot}

    manifest = %UiManifest{
      manifest_revision: "setup",
      selected_renderers: Enum.filter(offers.renderer_offers, &(&1.version == 1)),
      providers: [%UiProvider{provider_id: @licensing, declarations: [notice]}]
    }

    {_runtime, gateway} =
      start_controlled_peer(offers, [editable_slots: [slot.key]], manifest, Extension)

    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    {:ok, addons, _html} = live(conn, "/bo/addons")

    assert_receive {:gateway_ui_request, ^gateway, render_id,
                    %{
                      operation: {:render, %{target: %{destination: {:contribution_id, "setup"}}}}
                    }},
                   2_000

    view = %UiView{
      manifest_revision: "setup",
      view_revision: "setup-view",
      view_handle: "setup-handle",
      root_node_id: 1,
      nodes: [
        %UiNode{
          node_id: 1,
          renderer_key: "zaq.display.notice",
          content: %UiContent{
            label: "Gateway enrollment required",
            text: "Complete enrollment with the ZAQ Portal.",
            tone: :INFO
          },
          regions: [%UiRegion{name: "actions", child_ids: [2]}]
        },
        %UiNode{
          node_id: 2,
          renderer_key: "zaq.inline.host-link",
          content: %UiContent{
            label: "Go to Gateway enrollment",
            value: %UiValue{value: {:string_value, "gateway.enrollment"}}
          }
        }
      ]
    }

    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, view}})
    render_async(addons, 2_000)
    assert has_element?(addons, "[role=status] strong", "Gateway enrollment required")
    assert has_element?(addons, ~s(a[href="/bo/gateway-enrollment"]), "Go to Gateway enrollment")
    refute has_element?(addons, "#addons-extension-intro input")
    refute has_element?(addons, "#addons-extension-content button")

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      protocol_version: 1,
      request_id: "enrolled-change",
      payload: {:ui_manifest_invalidated, %UiManifestInvalidated{manifest_revision: "enrolled"}}
    })

    assert_receive {:gateway_ui_request, ^gateway, discover_id, %{operation: {:discover, _}}},
                   2_000

    [provider] = manifest.providers
    provider = %{provider | declarations: [%{notice | id: "content"}]}
    next = %{manifest | manifest_revision: "enrolled", providers: [provider]}
    push_peer_reply(gateway, discover_id, %UiReply{outcome: {:manifest, next}})

    assert_receive {:gateway_ui_request, ^gateway, content_id,
                    %{
                      operation:
                        {:render, %{target: %{destination: {:contribution_id, "content"}}}}
                    }},
                   2_000

    push_peer_reply(gateway, content_id, %UiReply{
      outcome: {:view, %{licensing_mutation_view() | manifest_revision: "enrolled"}}
    })

    render_async(addons, 2_000)
    assert has_element?(addons, "#addons-extension-content button", "Fetch licenses")
    refute has_element?(addons, "#addons-extension-content a", "Go to Gateway enrollment")
  end

  @tag :ui_inventory_fixture
  test "renders actual Gateway regions, pagination, drawers and same-provider named links", %{
    conn: conn
  } do
    server = start_gateway(Renderer.offers())
    user = super_admin_fixture(%{must_change_password: false})

    mounts = [
      %{id: "inventory", request: slot("addons.content", "content")},
      %{id: "details", request: page(@inventory, "inventory")},
      %{id: "audit", request: page("checkpoint.audit-b", "inventory")}
    ]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    assert has_element?(view, "#inventory table th", "Item")
    assert has_element?(view, "#inventory tbody td button", "Review item 7")
    assert has_element?(view, "#audit", "Audit log")
    assert has_element?(view, "#details a", "Item 7")
    refute has_element?(view, "#details a[onclick]")

    view |> element("#inventory button", "Next page") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#inventory tbody td button", "Review item 8")

    view |> element("#inventory button", "Review item 8") |> render_click()
    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#inventory [role=dialog]", "Read-only inventory review")
    refute has_element?(view, "#inventory [role=dialog] input")
    assert has_element?(view, "#inventory [data-return-focus-id='inventory-main-node-6']")
    view |> element("#inventory [role=dialog] button", "Close") |> render_click()
    render_async(view, 2_000)
    refute has_element?(view, "#inventory [role=dialog]")

    view |> element("#details button", "Edit settings") |> render_click()
    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#details [role=dialog] input[type=checkbox]")
    refute has_element?(view, "#details [role=dialog] input[type=checkbox][checked]")

    view
    |> form("#details [role=dialog] form", fields: %{"3" => "false"})
    |> put_submitter("#details [role=dialog] button[type=submit]")
    |> render_submit()

    render_async(view, 2_000)
    assert has_element?(view, "#details [role=status]", "No changes were applied.")
    view |> element("#details button[aria-label='Close drawer']") |> render_click()

    view |> element("#details a", "Item 7") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#details h2", "Inventory item")
    assert has_element?(view, "#details-main-node-3", "7")
    refute has_element?(view, "#details a", "Item 7")
    assert has_element?(view, "#audit", "Audit log")
  end

  @tag :ui_inventory_fixture
  test "protected extension routes resolve positional URLs and navigate named links", %{
    conn: conn
  } do
    {server, gateway, _root} = start_named_inventory()

    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    base = "/bo/extensions/#{@inventory}"

    {:ok, detail, _html} = live(conn, "#{base}/item/8")
    render_async(detail, 2_000)
    assert has_element?(detail, "#extension-page-content h2", "Inventory item")
    assert has_element?(detail, "#extension-page-content-main-node-3", "8")

    {:ok, view, _html} = live(conn, "#{base}/inventory")
    render_async(view, 2_000)
    assert has_element?(view, "#extension-sidebar a[aria-current=page][href='#{base}/inventory']")
    assert has_element?(view, "#bo-sidebar a[href='/bo/dashboard']", "Dashboard")
    view |> element("#extension-page-content a", "Item 7") |> render_click()
    assert_patch(view, "#{base}/item?item=7")
    render_async(view, 2_000)
    assert has_element?(view, "#extension-page-content-main-node-3", "7")

    render_patch(view, "#{base}/inventory")
    render_async(view, 2_000)
    assert has_element?(view, "#extension-page-content a", "Item 7")

    render_patch(view, "#{base}/item?item=7&item=8")
    assert has_element?(view, "[role=status]", "This extension page is unavailable.")
    refute has_element?(view, "#extension-page-content h2", "Inventory item")

    staff = staff_fixture()
    assert {:ok, _} = Accounts.update_user(user, %{role_id: staff.role_id})
    render_async(detail, 2_000)
    refute has_element?(detail, "#extension-sidebar a")

    assert {:ok, {generation, revision}, _catalog} = Extension.ui_catalog(server: server)
    assert Rust.invalidate_catalog(gateway)

    wait_for_catalog(server, 250, fn context ->
      match?({^generation, current} when current > revision, context)
    end)

    render_async(detail, 2_000)
    assert has_element?(detail, "[role=status]", "This extension page is unavailable.")
    refute has_element?(detail, "#extension-page-content h2", "Inventory item")
    refute has_element?(detail, "#extension-sidebar a")
  end

  @tag :ui_inventory_fixture
  test "managed sidebar places the chosen icon and link under Data and removes stale links", %{
    conn: conn
  } do
    {server, gateway, _root} =
      start_named_peer(:inventory, menu_fixture?: true, menu_offers?: true)

    await_gateway(gateway, "UI inventory ready")

    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    url = "/bo/extensions/#{@inventory}/inventory"
    audit_url = "/bo/extensions/checkpoint.audit-b/inventory"

    assert {:ok, {generation, revision}, catalog} = Extension.ui_catalog(server: server)

    assert %{section_key: "data", icon_key: "users"} =
             catalog.declarations[{@inventory, :DECLARATION_ROLE_MENU, "inventory"}]

    assert Map.has_key?(
             catalog.declarations,
             {@inventory, :DECLARATION_ROLE_MENU, "inventory-copy"}
           )

    refute Map.has_key?(catalog.declarations, {@inventory, :DECLARATION_ROLE_MENU, "unoffered"})

    {:ok, view, _html} = live(conn, url)
    html = render_async(view, 2_000)
    data_links = html |> LazyHTML.from_document() |> LazyHTML.query("#section-data a")
    assert LazyHTML.attribute(data_links, "href") == ["/bo/ingestion", "/bo/people", url]
    assert has_element?(view, "#section-data[data-extension-active=true]")
    assert has_element?(view, "#section-data a[aria-current=page][href='#{url}']", "Inventory")
    refute has_element?(view, "#section-data-items.closed")
    refute has_element?(view, "#bo-sidebar a", "Inventory copy")
    assert has_element?(view, "#extension-sidebar a[href='#{audit_url}']", "Audit log")
    assert has_element?(view, "#extension-page-content a", "Item 7")
    menu_icon = view |> element("#section-data a[href='#{url}']") |> render()

    icon =
      render_component(&IconRegistry.icon/1,
        namespace: "nav",
        name: "users",
        class: "w-[18px] h-[18px] flex-shrink-0"
      )

    assert svg_paths(menu_icon) == svg_paths(icon)

    staff = staff_fixture(%{must_change_password: false})

    staff_conn =
      init_test_session(build_conn(), %{
        user_id: staff.id,
        bo_session_nonce: staff.bo_session_nonce
      })

    {:ok, denied, _html} = live(staff_conn, url)
    render_async(denied, 2_000)
    refute has_element?(denied, "#bo-sidebar a[href='#{url}']")
    assert has_element?(denied, "[role=status]", "This extension page is unavailable.")

    assert Rust.invalidate_catalog(gateway)
    await_gateway(gateway, "UI inventory replaced")
    wait_for_catalog(server, 250, &match?({^generation, current} when current > revision, &1))

    render_async(view, 2_000)
    refute has_element?(view, "#bo-sidebar a[href='#{url}']")
    assert has_element?(view, "#extension-sidebar a[href='#{audit_url}']")
    assert has_element?(view, "#extension-page-content a", "Item 7")

    %{reader: reader} = :sys.get_state(server)
    Process.exit(reader.pid, :kill)

    wait_for_catalog(server, 250, fn {current_generation, _} ->
      current_generation != generation
    end)

    render_async(view, 2_000)

    refute has_element?(view, "#bo-sidebar a[href='#{url}']")
    assert has_element?(view, "#extension-sidebar a[href='#{audit_url}']")

    assert :ok = Rust.stop(gateway)
    wait_for_gateway_outage(server, 250)
    render_async(view, 2_000)
    refute has_element?(view, "#extension-sidebar a")
    assert has_element?(view, "#section-data a[href='/bo/people']", "People Directory")
  end

  @tag :ui_inventory_fixture
  test "the navigation fixture keeps legacy discovery peers on the System extensions section", %{
    conn: conn
  } do
    {server, gateway, _root} = start_named_peer(:inventory, menu_fixture?: true)
    await_gateway(gateway, "UI inventory ready")

    assert {:ok, _context, catalog} = Extension.ui_catalog(server: server)

    assert %{section_key: "system", icon_key: "settings"} =
             catalog.declarations[{@inventory, :DECLARATION_ROLE_MENU, "inventory"}]

    refute Map.has_key?(
             catalog.declarations,
             {@inventory, :DECLARATION_ROLE_MENU, "inventory-copy"}
           )

    refute Map.has_key?(catalog.declarations, {@inventory, :DECLARATION_ROLE_MENU, "unoffered"})

    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    url = "/bo/extensions/#{@inventory}/inventory"
    {:ok, view, _html} = live(conn, url)
    render_async(view, 2_000)

    assert has_element?(
             view,
             "#extension-sidebar a[aria-current=page][href='#{url}']",
             "Inventory"
           )

    refute has_element?(view, "#section-data a[href='#{url}']")
    assert has_element?(view, "#extension-page-content a", "Item 7")
  end

  @tag :ui_inventory_fixture
  test "System Configuration hosts and retires a namespaced Gateway tab", %{conn: conn} do
    start_named_inventory()
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    tab = "ext.#{@inventory}.inventory"
    url = "/bo/system-config?tab=#{tab}"
    selector = "#system-configuration-extension"

    {:ok, view, _html} = live(conn, url)
    render_async(view, 2_000)

    assert has_element?(
             view,
             "button[phx-value-tab='#{tab}'][aria-current=page]",
             "Inventory settings"
           )

    assert has_element?(view, "#{selector} input[type=checkbox]")

    view
    |> form("#{selector} form", fields: %{"3" => "false"})
    |> put_submitter("#{selector} button[type=submit]")
    |> render_submit()

    render_async(view, 2_000)
    assert has_element?(view, "#{selector} [role=status]", "No changes were applied.")

    view |> element("#ai-credentials-tab") |> render_click()
    assert_patch(view, "/bo/system-config?tab=ai_credentials")
    refute has_element?(view, "#{selector} form")

    render_patch(view, url)
    render_async(view, 2_000)
    assert has_element?(view, "#{selector} input[type=checkbox]")
    refute has_element?(view, "#{selector} [role=status]", "No changes were applied.")

    staff = staff_fixture()
    assert {:ok, _} = Accounts.update_user(user, %{role_id: staff.role_id})
    render_async(view, 2_000)
    refute has_element?(view, "button[phx-value-tab='#{tab}']")
    refute has_element?(view, "#{selector} form")
    assert has_element?(view, "#ai-credentials-tab[aria-current=page]")

    render_patch(view, url)
    refute has_element?(view, "#{selector} form")
  end

  @tag :ui_inventory_fixture
  test "hosts the intro, Dashboard and configuration contributions on their declared surfaces", %{
    conn: conn
  } do
    server = start_gateway(Renderer.offers())
    user = super_admin_fixture(%{must_change_password: false})

    mounts = [
      %{id: "intro", request: slot("addons.intro.actions", "intro")},
      %{id: "dashboard", request: slot("dashboard.addons", "dashboard")},
      %{id: "settings", request: slot("system-config.tabs", "settings")}
    ]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    assert has_element?(view, "#settings input[type=checkbox]")
    assert has_element?(view, "#dashboard", "Inventory at a glance")

    view |> element("#intro button", "Open inventory") |> render_click()
    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#intro a", "Item 7")

    view |> element("#dashboard button", "Review stock") |> render_click()
    render_async(view, 2_000)
    render_async(view, 2_000)
    assert has_element?(view, "#dashboard [role=dialog]", "Read-only inventory review")
    refute has_element?(view, "#dashboard [role=dialog] form")
    assert has_element?(view, "#settings input[type=checkbox]")
  end

  @tag :ui_inventory_fixture
  test "accordion requires the exact native offer and authorization", %{conn: conn} do
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "folded", request: page(@inventory, "folded")}]
    without_accordion = Enum.reject(Renderer.offers(), &(&1.key == "zaq.group.accordion"))

    for {offers, supported?} <- [{without_accordion, false}, {Renderer.offers(), true}] do
      server = start_gateway(offers)
      {:ok, view, _html} = render_surface(conn, server, user, mounts)
      render_async(view, 2_000)

      assert has_element?(view, "#folded details summary", "Inventory notes") == supported?

      assert has_element?(view, "#folded", "This view needs an unsupported component.") ==
               not supported?
    end

    {fixture_user, server} =
      {user_fixture(%{must_change_password: false}), start_gateway(Renderer.offers())}

    {:ok, view, _html} = render_surface(conn, server, fixture_user, mounts)
    render_async(view, 2_000)
    refute has_element?(view, "#folded details")
  end

  @tag :ui_interactions_fixture
  test "submits protected text and a bounded file through their own controls", %{conn: conn} do
    server = start_gateway(Renderer.offers(), :interactions)
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "checkpoint", request: page(@inventory, "interactions")}]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    form_id = "#checkpoint-main-node-2"
    password = "#{form_id} input[type=password]"
    marker = "synthetic-þ-checkpoint"
    assert has_element?(view, "#{form_id}[phx-auto-recover=ignore]")
    assert has_element?(view, "#{password}[name='protected_secret[3]']")
    assert has_element?(view, "#{password}[id$='-value-0']")
    refute has_element?(view, "#{password}[value]:not([value=''])")

    view
    |> form(form_id, %{fields: %{"4" => "false"}, protected_secret: %{"3" => marker}})
    |> put_submitter("#{form_id} button[type=submit]")
    |> render_submit()

    refute render_async(view, 2_000) =~ marker
    assert has_element?(view, "#checkpoint [role=status]", "Changes applied.")
    assert has_element?(view, "#{form_id} button[type=submit][disabled]")
    assert has_element?(view, "#{password}[id$='-value-1']")
    refute has_element?(view, "#{password}[value]:not([value=''])")

    upload_form = "#checkpoint-main-node-6"
    upload_name = upload_input_name(view, upload_form)

    invalid =
      file_input(view, upload_form, upload_name, [
        %{name: "probe.txt", content: "x", type: "application/octet-stream"}
      ])

    assert {:error, _} = render_upload(invalid, "probe.txt")

    assert has_element?(
             view,
             "#{upload_form} [role=alert]",
             "Choose a file with the requested extension."
           )

    view |> element("#{upload_form} button", "Remove file") |> render_click()
    refute has_element?(view, "#{upload_form}", "probe.txt")

    upload =
      file_input(view, upload_form, upload_name, [
        %{name: "probe.zaqlic", content: <<0, 255>>, type: "application/octet-stream"}
      ])

    assert render_upload(upload, "probe.zaqlic") =~ "probe.zaqlic"
    refute has_element?(view, "#{upload_form} button[type=submit][disabled]")

    view
    |> form(upload_form)
    |> put_submitter("#{upload_form} button[type=submit]")
    |> render_submit()

    render_async(view, 2_000)

    assert has_element?(view, "#{upload_form} button[type=submit][disabled]")
    refute render(view) =~ "probe.zaqlic"
  end

  @tag :ui_interactions_fixture
  test "confirmation requires a fresh gesture and receipt items remain distinct", %{conn: conn} do
    server = start_gateway(Renderer.offers(), :interactions)
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "checkpoint", request: page(@inventory, "interactions")}]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)
    view |> element("#checkpoint button", "confirm") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#checkpoint [role=alertdialog]", "Continue?")
    view |> element("#checkpoint [role=alertdialog] button", "Cancel") |> render_click()
    render_async(view, 2_000)
    refute has_element?(view, "#checkpoint [role=alertdialog]")
    refute has_element?(view, "#checkpoint [role=status]", "Changes applied.")

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)
    view |> element("#checkpoint button", "confirm") |> render_click()
    render_async(view, 2_000)
    view |> element("#checkpoint [role=alertdialog] button", "Confirm") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#checkpoint [role=status]", "Changes applied.")

    view |> element("#checkpoint button", "fetch-blocked") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#checkpoint ol li", "Item 1: Staged")
    assert has_element?(view, "#checkpoint ol li", "Item 2: Blocked")

    view |> element("#checkpoint button", "fetch-unknown") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#checkpoint ol li", "Item 1: Staged")
    assert has_element?(view, "#checkpoint ol li", "Item 2: Outcome unknown")
  end

  @tag :ui_interactions_fixture
  test "an invalid effect cannot hide a valid receipt or unspend the mutation", %{conn: conn} do
    server = start_gateway(Renderer.offers(), :interactions)
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "checkpoint", request: page(@inventory, "interactions")}]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    view |> element("#checkpoint button", "bad-effect") |> render_click()
    render_async(view, 2_000)

    assert has_element?(view, "#checkpoint [role=status]", "Changes applied.")
    assert has_element?(view, "#checkpoint button[disabled]", "bad-effect")

    view |> element("#checkpoint button", "invalid-item") |> render_click()
    render_async(view, 2_000)

    assert has_element?(view, "#checkpoint button[disabled]", "invalid-item")
    assert has_element?(view, "#checkpoint", "Gateway could not confirm the outcome.")
    refute has_element?(view, "#checkpoint [role=status]", "Changes applied.")
  end

  @tag :ui_interactions_fixture
  test "upload selections are bounded and discarded on invalidation", %{conn: conn} do
    {server, gateway, _root} = start_peer(Renderer.offers(), :interactions)
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "checkpoint", request: page(@inventory, "interactions")}]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    upload_form = "#checkpoint-main-node-6"
    upload_name = upload_input_name(view, upload_form)

    for {filename, bytes, error} <- [
          {"empty.zaqlic", "", "Choose a nonempty file within the size limit."},
          {"large.zaqlic", <<0, 1, 2, 3, 4>>, "This file exceeds the allowed size."}
        ] do
      upload = file_input(view, upload_form, upload_name, [%{name: filename, content: bytes}])
      assert {:error, _} = render_upload(upload, filename)
      assert has_element?(view, "#{upload_form} [role=alert]", error)
      view |> element("#{upload_form} button", "Remove file") |> render_click()
    end

    upload =
      file_input(view, upload_form, upload_name, [%{name: "stale.zaqlic", content: <<0, 255>>}])

    assert render_upload(upload, "stale.zaqlic") =~ "stale.zaqlic"
    assert {:ok, {generation, revision}, _catalog} = Extension.ui_catalog(server: server)
    assert Rust.invalidate_catalog(gateway)

    wait_for_catalog(server, 250, fn context ->
      match?({^generation, current} when current > revision, context)
    end)

    render_async(view, 2_000)
    assert has_element?(view, upload_form)
    refute has_element?(view, upload_form, "stale.zaqlic")
    refute upload_input_name(view, upload_form) == upload_name

    view
    |> form(upload_form)
    |> put_submitter("#{upload_form} button[type=submit]")
    |> render_submit()

    assert has_element?(view, "#checkpoint", "Some values could not be submitted.")
    refute has_element?(view, "#checkpoint [role=status]", "Changes applied.")
  end

  @tag :ui_interactions_fixture
  test "invalidation preserves a pending receipt and authorization loss withholds it", %{
    conn: conn
  } do
    {server, gateway, _root} = start_peer(Renderer.offers(), :interactions)
    user = super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "checkpoint", request: page(@inventory, "interactions")}]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)
    assert {:ok, {generation, revision}, _catalog} = Extension.ui_catalog(server: server)

    view |> element("#checkpoint button", "pending") |> render_click()
    await_gateway(gateway, "UI interactions pending")
    assert Rust.invalidate_catalog(gateway)

    wait_for_catalog(server, 250, fn {current_generation, current_revision} ->
      current_generation == generation and current_revision > revision
    end)

    assert Rust.release_interaction(gateway)
    await_gateway(gateway, "UI interactions released: true")
    render_async(view, 2_000)

    assert has_element?(view, "#checkpoint ol li", "Item 1: Applied")
    assert has_element?(view, "#checkpoint button", "pending")

    view |> element("#checkpoint button", "pending") |> render_click()
    await_gateway(gateway, "UI interactions pending")
    staff = staff_fixture()
    assert {:ok, _} = Accounts.update_user(user, %{role_id: staff.role_id})
    assert Rust.release_interaction(gateway)
    await_gateway(gateway, "UI interactions released: true")
    render_async(view, 2_000)

    refute has_element?(view, "#checkpoint [role=status]", "Changes applied.")
    refute has_element?(view, "#checkpoint button", "pending")
  end

  @tag :ui_licensing_fixture
  test "pairs real Gateway licensing Upload, effective summaries and scheduled history inspection",
       %{
         conn: conn
       } do
    {server, _gateway, root} = start_peer(Renderer.offers(), :licensing)
    user = super_admin_fixture(%{must_change_password: false})
    intro = [%{id: "intro", request: slot("addons.intro.actions", "intro", @licensing)}]
    content = [%{id: "licenses", request: slot("addons.content", "content", @licensing)}]
    dashboard = [%{id: "dashboard", request: slot("dashboard.addons", "dashboard", @licensing)}]

    {:ok, view, _html} = render_surface(conn, server, user, dashboard)
    render_async(view, 2_000)

    assert has_element?(view, "#dashboard", "Running in basic mode"),
           surface_text(view, "#dashboard")

    refute has_element?(view, "#dashboard form, #dashboard button, #dashboard table")

    {:ok, view, _html} = render_surface(conn, server, user, intro)
    render_async(view, 2_000)
    upload_license(view, root, "initial.zaqlic")
    assert has_element?(view, "#intro [role=status]", "Changes applied.")

    {:ok, view, _html} = render_surface(conn, server, user, dashboard)
    render_async(view, 2_000)
    assert has_element?(view, "#dashboard", "Active Gateway license")
    assert has_element?(view, "#dashboard .break-all", ~r/\w{8}-\w{4}-\w{4}-\w{4}-\w{12}/)
    refute has_element?(view, "#dashboard", "Expires:")
    assert has_element?(view, "#dashboard dt", "Days Left")
    assert has_element?(view, "#dashboard dd[style*=danger]", "0")
    refute has_element?(view, "#dashboard form, #dashboard button, #dashboard table")

    {:ok, view, _html} = render_surface(conn, server, user, content)
    render_async(view, 2_000)
    assert has_element?(view, "#licenses h2", "Add-ons for the current license")
    assert has_element?(view, "#licenses h4", "Supported")
    assert has_element?(view, "#licenses", "gateway.offline")
    assert has_element?(view, "#licenses", "v1 · Declared optional")
    assert has_element?(view, "#licenses h4", "Unavailable")
    assert has_element?(view, "#licenses", "unknown.addon")
    assert has_element?(view, "#licenses", "v2 · Declared required")
    assert has_element?(view, "#licenses", "1 entitlement is unavailable on this Gateway.")

    assert has_element?(view, "#licenses table", "Current")
    assert has_element?(view, "#licenses button[disabled]", "Fetch licenses")

    {:ok, view, _html} = render_surface(conn, server, user, intro)
    render_async(view, 2_000)
    upload_license(view, root, "initial.zaqlic")
    assert has_element?(view, "#intro [role=status]", "No changes were applied.")

    {:ok, view, _html} = render_surface(conn, server, user, intro)
    render_async(view, 2_000)
    upload_license(view, root, "renewal.zaqlic")

    assert has_element?(view, "#intro-outcomes li:nth-child(1)", "Staged"),
           surface_text(view, "#intro")

    {:ok, view, _html} = render_surface(conn, server, user, content)
    render_async(view, 2_000)
    refute has_element?(view, "#licenses [role=dialog]")
    assert has_element?(view, "#licenses table", "Upcoming")

    view
    |> element("#licenses table button[aria-pressed=false]", "View add-ons")
    |> render_click()

    render_async(view, 2_000)
    render_async(view, 2_000)

    assert has_element?(view, "#licenses h2", "Add-ons for selected license"),
           surface_text(view, "#licenses")

    assert has_element?(view, "#licenses", "Not effective in this snapshot")
    assert has_element?(view, "#licenses dt", "Predecessor")
    assert has_element?(view, "#licenses dt", "Starts")
    assert has_element?(view, "#licenses dt", "Expires")
    assert has_element?(view, "#licenses dd", ~r/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}/)
    assert has_element?(view, "#licenses", "Unsupported version")
    assert has_element?(view, "#licenses button[aria-pressed=true]")
    refute has_element?(view, "#licenses [role=dialog], #licenses form")

    view
    |> element("#licenses table button[aria-pressed=false]", "View add-ons")
    |> render_click()

    render_async(view, 2_000)
    assert has_element?(view, "#licenses h2", "Add-ons for the current license")
  end

  @tag :ui_licensing_parallel_fixture
  test "licensing surfaces render concurrently with peer-side admission", %{conn: conn} do
    {server, _gateway, _root} = start_peer(Renderer.offers(), :licensing)
    user = super_admin_fixture(%{must_change_password: false})

    mounts = [
      %{id: "intro", request: slot("addons.intro.actions", "intro", @licensing)},
      %{id: "licenses", request: slot("addons.content", "content", @licensing)},
      %{id: "dashboard", request: slot("dashboard.addons", "dashboard", @licensing)}
    ]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)

    assert has_element?(view, "#intro input[type=file]"), surface_text(view, "#intro")
    assert has_element?(view, "#licenses table"), surface_text(view, "#licenses")

    assert has_element?(view, "#dashboard", "Running in basic mode"),
           surface_text(view, "#dashboard")
  end

  @tag :ui_combined_provider_fixture
  test "one managed Gateway stream serves licensing, Inventory and Audit independently", %{
    conn: conn
  } do
    {server, gateway, root} = start_peer(Renderer.offers(), :combined)
    user = super_admin_fixture(%{must_change_password: false})

    mounts = [
      %{id: "intro", request: slot("addons.intro.actions", "intro", @licensing)},
      %{id: "inventory", request: page(@inventory, "inventory")},
      %{id: "audit", request: page("checkpoint.audit-b", "inventory")},
      %{id: "dashboard", request: slot("dashboard.addons", "dashboard", @licensing)}
    ]

    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    render_async(view, 2_000)
    assert has_element?(view, "#intro input[type=file]")
    assert has_element?(view, "#inventory a", "Item 7")
    assert has_element?(view, "#audit h2", "Audit log")
    refute has_element?(view, "#inventory input[type=file], #audit input[type=file]")
    assert encrypted_license_selection() == %{}

    view |> element("#inventory a", "Item 7") |> render_click()
    render_async(view, 2_000)
    assert has_element?(view, "#inventory-main-node-3", "7")
    assert has_element?(view, "#audit h2", "Audit log")
    assert encrypted_license_selection() == %{}

    upload_license(view, root, "initial.zaqlic")
    assert has_element?(view, "#intro [role=status]", "Changes applied.")
    assert has_element?(view, "#inventory-main-node-3", "7")
    assert has_element?(view, "#audit h2", "Audit log")

    assert {:ok, {generation, revision}, _catalog} = Extension.ui_catalog(server: server)
    assert Rust.revoke_audit(gateway)
    await_gateway(gateway, "UI combined revoke-audit")
    assert Rust.invalidate_catalog(gateway)

    wait_for_catalog(server, 250, fn context ->
      match?({^generation, current} when current > revision, context)
    end)

    render_async(view, 2_000)
    refute has_element?(view, "#audit h2", "Audit log")
    assert has_element?(view, "#inventory-main-node-3", "7")
    assert has_element?(view, "#intro input[type=file]")
    assert has_element?(view, "#dashboard dt", "Entitlements")
    assert has_element?(view, "#dashboard dd", "2")
    assert map_size(encrypted_license_selection()) == 2
  end

  @tag :ui_licensing_parallel_fixture
  test "Add-ons and Dashboard use the same Gateway provider and retain native content", %{
    conn: conn
  } do
    stub_system_timezone("GMT+05:30")
    {_server, _gateway, root} = start_named_peer(:licensing)

    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    {:ok, addons, _html} = live(conn, "/bo/addons")
    render_async(addons, 2_000)

    assert has_element?(addons, "#request-addons[href^='mailto:']")
    assert has_element?(addons, "#addons-contact-sales[href^='mailto:']")
    assert has_element?(addons, "#addon-example-ontology")

    assert has_element?(
             addons,
             "#addons-extension-content table",
             "No licenses in this snapshot."
           )

    assert has_element?(addons, "#addons-extension-intro button[type=submit][disabled]")
    refute has_element?(addons, "#addons-extension-content", "Provided by ZAQ Gateway")
    refute has_element?(addons, "#gateway-licenses")

    selector = "#addons-extension-intro form"
    filename = "initial.zaqlic"
    content = File.read!(Path.join(root, filename))

    rejected =
      file_input(addons, selector, upload_input_name(addons, selector), [
        %{name: "legacy.zaq-license", content: content}
      ])

    assert {:error, _} = render_upload(rejected, "legacy.zaq-license")

    assert has_element?(
             addons,
             "#addons-extension-intro [role=alert]",
             "Choose a file with the requested extension."
           )

    assert encrypted_licensing_rows() == %{}
    addons |> element("#addons-extension-intro button", "Remove file") |> render_click()

    upload =
      file_input(addons, selector, upload_input_name(addons, selector), [
        %{name: filename, content: content}
      ])

    assert render_upload(upload, filename) =~ filename

    addons
    |> form(selector)
    |> put_submitter("#{selector} button[type=submit]")
    |> render_submit()

    render_async(addons, 2_000)
    render_async(addons, 2_000)

    assert has_element?(addons, "#addons-extension-intro [role=status]", "Changes applied.")

    assert has_element?(
             addons,
             "#addons-extension-content",
             "gateway.offline"
           )

    assert has_element?(addons, "#addons-extension-content h4", "Supported")
    assert has_element?(addons, "#addons-extension-content button[aria-pressed=true]")
    refute has_element?(addons, "#addons-extension-content [role=dialog]")

    [_, claims, _] = String.split(content, ".")

    %{"not_before" => starts, "expires_at" => expires} =
      claims |> Base.url_decode64!(padding: false) |> Jason.decode!()

    [starts, expires] =
      for seconds <- [starts, expires] do
        seconds
        |> DateTime.from_unix!()
        |> DateTime.add(19_800, :second)
        |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
      end

    assert has_element?(addons, "#addons-extension-content table td", expires)
    assert has_element?(addons, "#addons-extension-content dd", starts)
    assert has_element?(addons, "#addons-extension-content dd", expires)

    {:ok, dashboard, _html} = live(conn, "/bo/dashboard")
    render_async(dashboard, 2_000)

    assert has_element?(
             dashboard,
             "#dashboard-extension-addons",
             "Active Gateway license"
           )

    assert has_element?(
             dashboard,
             "#dashboard-extension-addons dt",
             "Entitlements"
           )

    assert has_element?(dashboard, "#dashboard-extension-addons dd", "2")

    refute has_element?(
             dashboard,
             "#dashboard-extension-addons form, #dashboard-extension-addons button"
           )

    assert has_element?(dashboard, "#dashboard-addons-card a[href='/bo/addons']", "View Add-ons")
    assert has_element?(dashboard, "#dashboard-addons-card #dashboard-extension-health")

    staff = staff_fixture()
    assert {:ok, _} = Accounts.update_user(user, %{role_id: staff.role_id})
    render_async(addons, 2_000)
    render_async(dashboard, 2_000)

    refute has_element?(addons, "#addons-extension-intro form")
    refute has_element?(addons, "#addons-extension-content table")
    refute has_element?(dashboard, "#dashboard-extension-addons", "Entitlements:")

    assert has_element?(
             dashboard,
             "#dashboard-addons-card",
             "License details are available to super admins."
           )

    assert has_element?(addons, "#request-addons")
  end

  @tag :ui_inventory_fixture
  test "licensing placements do not mount an unrelated provider or recreate controls", %{
    conn: conn
  } do
    start_named_inventory()
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    {:ok, addons, _html} = live(conn, "/bo/addons")
    render_async(addons, 2_000)
    refute has_element?(addons, "#addons-gateway-card, #addons-gateway-connection")
    refute has_element?(addons, "#addons-extension-intro form")
    refute has_element?(addons, "#addons-extension-content table")
    refute has_element?(addons, "#gateway-licenses")

    {:ok, dashboard, _html} = live(conn, "/bo/dashboard")
    render_async(dashboard, 2_000)
    refute has_element?(dashboard, "#dashboard-extension-addons", "Inventory at a glance")
    assert has_element?(dashboard, "#dashboard-addons-card", "Gateway connected")
    refute has_element?(dashboard, "#dashboard-addons-card", "Running in basic mode")
    assert has_element?(dashboard, "#dashboard-addons-card a[href='/bo/addons']")
  end

  @tag :ui_licensing_fixture
  test "a reachable, unenrolled Gateway contributes one native Add-ons notice", %{conn: conn} do
    suspend_default_extension()
    start_peer(Renderer.offers(), :licensing, Extension, seed?: false)

    user = super_admin_fixture(%{must_change_password: false})
    session = %{user_id: user.id, bo_session_nonce: user.bo_session_nonce}
    {:ok, addons, _html} = conn |> init_test_session(session) |> live("/bo/addons")
    html = render_async(addons, 2_000)

    assert [["Gateway enrollment required"]] = Regex.scan(~r/Gateway enrollment required/, html)

    assert has_element?(
             addons,
             ~s(#addons-extension-content a[href="/bo/gateway-enrollment"]),
             "Go to Gateway enrollment"
           )

    refute has_element?(addons, "#addons-gateway-connection, #addons-extension-intro input")

    refute has_element?(
             addons,
             "#addons-extension-content button, #addons-extension-content table"
           )

    refute html =~ "Gateway content is temporarily unavailable."

    staff = staff_fixture(%{must_change_password: false})
    session = %{user_id: staff.id, bo_session_nonce: staff.bo_session_nonce}
    {:ok, restricted, _html} = conn |> init_test_session(session) |> live("/bo/addons")

    refute render_async(restricted, 2_000) =~ "Gateway enrollment required"

    refute has_element?(
             restricted,
             ~s(#addons-extension-content a[href="/bo/gateway-enrollment"])
           )
  end

  @tag :ui_licensing_fixture
  test "an unreadable Gateway enrollment record is not an enrollment prompt", %{conn: conn} do
    suspend_default_extension()
    write_gateway_setting("portal_enrollment_v1", "{}")
    start_peer(Renderer.offers(), :licensing, Extension, seed?: false)

    user = super_admin_fixture(%{must_change_password: false})
    session = %{user_id: user.id, bo_session_nonce: user.bo_session_nonce}
    {:ok, addons, _html} = conn |> init_test_session(session) |> live("/bo/addons")
    html = render_async(addons, 2_000)

    assert html =~ "Gateway enrollment status unavailable"
    refute html =~ "Gateway enrollment required"
    refute has_element?(addons, "#addons-extension-content a")
    refute has_element?(addons, "#addons-gateway-connection")
  end

  test "cold boot without a configured Gateway leaves Add-ons public and Dashboard basic",
       %{
         conn: conn
       } do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    {:ok, addons, cold_addons} = live(conn, "/bo/addons")
    refute cold_addons =~ "addons-gateway-connection"
    refute cold_addons =~ "Upload license"
    render_async(addons)

    for selector <- ~w(#request-addons #addon-example-ontology #addons-contact-sales) do
      assert has_element?(addons, selector)
    end

    refute has_element?(addons, "#addons-gateway-connection, #addons-extension-intro form")
    refute has_element?(addons, "#addons-gateway-card, #addons-extension-content table")

    {:ok, dashboard, cold_dashboard} = live(conn, "/bo/dashboard")
    refute cold_dashboard =~ "Gateway connection unavailable"
    render_async(dashboard)
    assert has_element?(dashboard, "#dashboard-extension-health[data-status=unconfigured]")
    assert has_element?(dashboard, "#dashboard-addons-card", "Running in basic mode")
    assert has_element?(dashboard, "#dashboard-addons-card a[href='/bo/addons']", "View Add-ons")
  end

  test "a configured stopped Gateway shows only connection recovery in Add-ons", %{
    conn: conn
  } do
    suspend_default_extension()
    {server, gateway, _manifest} = start_controlled_licensing_peer()
    ExtensionGateway.stop(gateway)
    wait_for_gateway_outage(server, 100)
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    {:ok, addons, cold_addons} = live(conn, "/bo/addons")
    refute cold_addons =~ "addons-gateway-connection"
    render_async(addons)
    assert has_element?(addons, "#addons-gateway-connection", "Gateway connection unavailable")

    refute has_element?(
             addons,
             "#addons-gateway-card, input[type=file], #addons-extension-content table"
           )

    refute has_element?(addons, "button", "Fetch licenses")
    addons |> element("#addons-gateway-connection button", "Check connection") |> render_click()
    render_async(addons)
    assert has_element?(addons, "#addons-gateway-connection", "Gateway connection unavailable")

    {:ok, dashboard, _html} = live(conn, "/bo/dashboard")
    render_async(dashboard)
    assert has_element?(dashboard, "#dashboard-addons-card", "Gateway connection unavailable")
    refute has_element?(dashboard, "#dashboard-addons-card", "Running in basic mode")
  end

  for {slot, present, missing} <- [
        {"addons.intro.actions", "#addons-extension-intro", "#addons-extension-content"},
        {"addons.content", "#addons-extension-content", "#addons-extension-intro"}
      ] do
    test "Add-ons renders #{slot} independently", %{conn: conn} do
      suspend_default_extension()
      {_server, gateway, _manifest} = start_controlled_licensing_peer(unquote(slot))
      user = super_admin_fixture(%{must_change_password: false})
      conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

      {:ok, addons, _html} = live(conn, "/bo/addons")

      assert_receive {:gateway_ui_request, ^gateway, request_id, %{operation: {:render, _}}},
                     2_000

      push_peer_reply(gateway, request_id, %UiReply{outcome: {:view, licensing_mutation_view()}})
      render_async(addons)
      assert has_element?(addons, unquote(present) <> " button", "Fetch licenses")
      refute has_element?(addons, unquote(missing) <> " button")
      refute has_element?(addons, "#addons-gateway-card, #addons-gateway-connection")
      refute_receive {:gateway_ui_request, ^gateway, _, %{operation: {:render, _}}}, 100
    end
  end

  test "a Dashboard-only licensing contribution leaves Add-ons public", %{conn: conn} do
    suspend_default_extension()
    {_server, gateway, _manifest} = start_controlled_licensing_peer("dashboard.addons")
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    {:ok, addons, _html} = live(conn, "/bo/addons")
    render_async(addons)
    assert has_element?(addons, "#request-addons")
    refute has_element?(addons, "#addons-gateway-connection, input[type=file]")
    refute_receive {:gateway_ui_request, ^gateway, _, %{operation: {:render, _}}}, 100

    {:ok, dashboard, _html} = live(conn, "/bo/dashboard")
    assert_receive {:gateway_ui_request, ^gateway, id, %{operation: {:render, _}}}, 2_000
    [node] = licensing_mutation_view().nodes

    summary = %{
      node
      | renderer_key: "zaq.display.text",
        control: nil,
        content: %UiContent{text: "Gateway dashboard contribution"}
    }

    push_peer_reply(gateway, id, %UiReply{
      outcome: {:view, %{licensing_mutation_view() | nodes: [summary]}}
    })

    render_async(dashboard)

    assert has_element?(
             dashboard,
             "#dashboard-extension-addons",
             "Gateway dashboard contribution"
           )

    refute has_element?(
             dashboard,
             "#dashboard-extension-addons button, #dashboard-extension-addons form"
           )
  end

  @tag :ui_licensing_fetch
  test "signed Portal Fetch applies the effective license and stages its renewal", %{conn: conn} do
    {view, conn} = start_fetch_surface(conn, "valid")
    fetch_licenses(view)

    assert has_element?(view, "#addons-extension-content [role=status]", "Changes applied.")

    assert has_element?(
             view,
             "#addons-extension-content-outcomes li:nth-child(1)",
             "Activated by Gateway"
           )

    assert has_element?(
             view,
             "#addons-extension-content-outcomes li:nth-child(2)",
             "Loaded, not active"
           )

    assert has_element?(view, "#addons-extension-content table", "Current")
    assert has_element?(view, "#addons-extension-content table", "Upcoming")

    snapshot = encrypted_license_selection()
    assert map_size(snapshot) == 3

    fetch_licenses(view)

    assert has_element?(
             view,
             "#addons-extension-content [role=status]",
             "No changes were applied."
           )

    assert has_element?(
             view,
             "#addons-extension-content-outcomes li:nth-child(1)",
             "Already loaded"
           )

    assert has_element?(
             view,
             "#addons-extension-content-outcomes li:nth-child(2)",
             "Already loaded"
           )

    assert encrypted_license_selection() == snapshot

    assert has_element?(
             view,
             "#addons-extension-content button:not([disabled])",
             "Fetch licenses"
           )

    fetch_licenses(view)

    assert has_element?(
             view,
             "#addons-extension-content-outcomes li:nth-child(1)",
             "Already loaded"
           )

    assert has_element?(
             view,
             "#addons-extension-content-outcomes li:nth-child(2)",
             "Already loaded"
           )

    assert has_element?(
             view,
             "#addons-extension-content button:not([disabled])",
             "Fetch licenses"
           )

    assert encrypted_license_selection() == snapshot
    assert_fetch_dashboard(conn)
  end

  @tag :ui_licensing_fetch
  test "signed Portal Fetch keeps the effective license when the successor is invalid", %{
    conn: conn
  } do
    {view, conn} = start_fetch_surface(conn, "partial")
    fetch_licenses(view)

    assert has_element?(view, "#addons-extension-content", "Only some changes were applied.")

    assert has_element?(
             view,
             "#addons-extension-content-outcomes li:nth-child(1)",
             "Activated by Gateway"
           )

    assert has_element?(view, "#addons-extension-content-outcomes li:nth-child(2)", "Rejected")
    assert has_element?(view, "#addons-extension-content table", "Current")
    refute has_element?(view, "#addons-extension-content table", "Upcoming")
    assert map_size(encrypted_license_selection()) == 2
    assert_fetch_dashboard(conn)
  end

  defp assert_fetch_dashboard(conn) do
    {:ok, dashboard, _html} = live(conn, "/bo/dashboard")
    render_async(dashboard, 2_000)

    assert has_element?(
             dashboard,
             "#dashboard-extension-addons",
             "Active Gateway license"
           )

    assert has_element?(dashboard, "#dashboard-extension-addons dt", "Entitlements")
    assert has_element?(dashboard, "#dashboard-extension-addons dd", "2")
  end

  defp encrypted_license_selection do
    # Each explicit Fetch can advance the delivery sequence without altering the installed licenses.
    Map.reject(encrypted_licensing_rows(), fn {key, _digest} ->
      String.starts_with?(key, "system.extension.gateway_state.license_v1.seq.")
    end)
  end

  defp start_fetch_surface(conn, mode) do
    suspend_default_extension()
    start_peer(Renderer.offers(), :licensing_fetch, Extension, portal_mode: mode)

    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
    {:ok, view, _html} = live(conn, "/bo/addons")
    render_async(view, 2_000)

    assert has_element?(view, "#addons-extension-content table", "No licenses in this snapshot.")
    {view, conn}
  end

  defp fetch_licenses(view) do
    view |> element("#addons-extension-content button", "Fetch licenses") |> render_click()
    render_async(view, 15_000)
    render_async(view, 2_000)
  end

  @tag :ui_licensing_restart
  test "Gateway restart retains the effective license and staged renewal in ZAQ storage", %{
    conn: conn
  } do
    {_server, gateway, root} = start_named_peer(:licensing)
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id, bo_session_nonce: user.bo_session_nonce})

    {:ok, addons, _html} = live(conn, "/bo/addons")
    render_async(addons, 2_000)
    selector = "#addons-extension-intro form"

    submit_license_file(addons, selector, root, "initial.zaqlic")
    render_async(addons, 2_000)
    assert has_element?(addons, "#addons-extension-content table", "Current")
    assert map_size(encrypted_licensing_rows()) == 2
    initial = encrypted_licensing_rows()

    submit_license_file(addons, selector, root, "initial.zaqlic")
    render_async(addons, 2_000)

    assert has_element?(
             addons,
             "#addons-extension-intro [role=status]",
             "No changes were applied."
           )

    assert encrypted_licensing_rows() == initial

    submit_license_file(addons, selector, root, "renewal.zaqlic")
    render_async(addons, 2_000)
    upload_outcomes = addons |> element("#addons-extension-intro-outcomes-portal") |> render()
    assert upload_outcomes =~ "Loaded, not active"
    assert has_element?(addons, "#addons-extension-content table", "Upcoming")
    persisted = encrypted_licensing_rows()
    assert map_size(persisted) == 3

    GenServer.stop(addons.pid)
    :ok = stop_supervised(root)
    Rust.stop(gateway)

    {_server, _gateway, _root} =
      start_peer(Renderer.offers(), :licensing, Extension, seed?: false)

    {:ok, addons, _html} = live(conn, "/bo/addons")
    render_async(addons, 2_000)
    assert has_element?(addons, "#addons-extension-content table", "Current")
    assert has_element?(addons, "#addons-extension-content table", "Upcoming")

    assert has_element?(
             addons,
             "#addons-extension-content",
             "gateway.offline"
           )

    assert has_element?(addons, "#addons-extension-content h4", "Supported")
    refute has_element?(addons, "#addons-extension-intro [role=status]", "Changes applied.")

    {:ok, dashboard, _html} = live(conn, "/bo/dashboard")
    render_async(dashboard, 2_000)

    assert has_element?(
             dashboard,
             "#dashboard-extension-addons",
             "Active Gateway license"
           )

    assert has_element?(dashboard, "#dashboard-extension-addons dt", "Entitlements")
    assert has_element?(dashboard, "#dashboard-extension-addons dd", "2")
    assert encrypted_licensing_rows() == persisted
  end

  for engine <- ~w(chromium firefox webkit) do
    @tag :real_browser
    @tag browser_engine: engine
    @tag timeout: 180_000
    test "#{engine}: an installation without Gateway stays in basic mode" do
      HistoryBrowser.run!(%{
        runner: @browser_runner,
        engine: unquote(engine),
        flow: :unconfigured,
        username: browser_admin().username
      })
    end

    @tag :real_browser
    @tag browser_engine: engine
    @tag timeout: 240_000
    test "#{engine}: enrollment replaces the Add-ons notice with management controls" do
      suspend_default_extension()

      {_server, _gateway, root} =
        start_peer(Renderer.offers(), :licensing_fetch, Extension,
          seed?: false,
          portal_mode: "valid"
        )

      HistoryBrowser.run!(
        %{
          runner: @browser_runner,
          engine: unquote(engine),
          flow: :enrollment,
          username: browser_admin().username
        },
        fn "verified-enrollment-binding", state ->
          # The signed test binding stands in for Portal completing enrollment.
          seed_peer(:licensing_fetch, root)
          {%{}, state}
        end
      )

      assert encrypted_licensing_rows() == %{}
    end

    @tag :real_browser
    @tag browser_engine: engine
    @tag timeout: 240_000
    test "#{engine}: native licensing and Inventory across navigation, role loss and reconnect" do
      {_server, gateway, root} = start_named_peer(:combined)
      admin = browser_admin()
      staff = staff_fixture()

      HistoryBrowser.run!(
        %{
          runner: @browser_runner,
          engine: unquote(engine),
          flow: :combined,
          username: admin.username,
          initial: Path.join(root, "initial.zaqlic"),
          renewal: Path.join(root, "renewal.zaqlic")
        },
        fn
          "licensing-refresh-due", state ->
            wait_for_fixture_licensing_refresh(state)

          "disconnect", state ->
            assert map_size(encrypted_licensing_rows()) == 3
            persisted = encrypted_licensing_rows()
            Rust.stop(gateway)
            {%{}, Map.put(state, :persisted, persisted)}

          "reconnect", state ->
            :ok = stop_supervised(root)
            start_peer(Renderer.offers(), :combined, Extension, seed?: false)
            {%{}, state}

          "authorization", state ->
            assert encrypted_licensing_rows() == state.persisted
            assert {:ok, _} = Accounts.update_user(admin, %{role_id: staff.role_id})
            {%{}, state}
        end
      )
    end

    @tag :real_browser
    @tag browser_engine: engine
    @tag timeout: 180_000
    test "#{engine}: signed Fetch repeats through fresh controls with ordered results" do
      suspend_default_extension()
      start_peer(Renderer.offers(), :licensing_fetch, Extension, portal_mode: "valid")
      admin = browser_admin()

      HistoryBrowser.run!(
        %{
          runner: @browser_runner,
          engine: unquote(engine),
          flow: :fetch,
          username: admin.username
        },
        fn
          "licensing-refresh-due", state ->
            wait_for_fixture_licensing_refresh(state)

          "fetched", state ->
            assert map_size(encrypted_license_selection()) == 3
            {%{}, Map.put(state, :persisted, encrypted_license_selection())}

          "fetched-again", state ->
            assert encrypted_license_selection() == state.persisted
            {%{}, state}
        end
      )
    end
  end

  for engine <- ~w(chromium firefox webkit) do
    @tag :real_browser
    @tag browser_engine: engine
    @tag timeout: 180_000
    test "#{engine}: a configuration tab retains ordinary edits and clears rejected protected input" do
      suspend_default_extension()
      {_server, gateway} = start_validation_peer(:configuration)
      admin = browser_admin()

      HistoryBrowser.run!(
        %{
          runner: @browser_runner,
          engine: unquote(engine),
          flow: :validation,
          username: admin.username
        },
        fn
          "configuration-opened", state ->
            assert_receive {:gateway_ui_request, ^gateway, request_id,
                            %{operation: {:render, _}}},
                           2_000

            push_peer_reply(gateway, request_id, %UiReply{outcome: {:view, validation_view()}})
            {%{}, state}

          "configuration-rejected", state ->
            request_id = assert_browser_submission(gateway, 0)

            reject_protected_without_refresh(gateway, request_id)

            {%{}, state}

          "configuration-saved", state ->
            request_id = assert_browser_submission(gateway, 1)

            push_peer_reply(gateway, request_id, %UiReply{
              mutation_status: :MUTATION_STATUS_APPLIED,
              outcome: {:ack, true}
            })

            {%{}, state}
        end
      )
    end
  end

  defp assert_browser_submission(gateway, count) do
    assert_receive {:gateway_ui_request, ^gateway, id,
                    %{operation: {:interact, %{submission: {:values, values}}}}},
                   2_000

    assert [%{id: "count", value: %{value: {:integer_value, ^count}}}] = values.fields
    assert [%{binding_id: "secret", data: "synthetic-browser-value"}] = values.protected_text
    id
  end

  for engine <- ~w(chromium firefox webkit) do
    @tag :real_browser
    @tag browser_engine: engine
    @tag timeout: 240_000
    test "#{engine}: inactive history pages and stale recovery require an explicit selection" do
      {_server, _gateway, root} = start_named_peer(:licensing_history)
      admin = browser_admin()

      HistoryBrowser.run!(
        %{
          runner: @browser_runner,
          engine: unquote(engine),
          flow: :history,
          username: admin.username,
          renewal: Path.join(root, "renewal.zaqlic")
        },
        fn
          "renewal-installed", state ->
            {%{}, Map.put(state, :persisted, encrypted_licensing_rows())}

          "stale-recovered", state ->
            assert encrypted_licensing_rows() == state.persisted
            {%{}, state}
        end
      )
    end
  end

  defp wait_for_fixture_licensing_refresh(state) do
    # Gateway schedules the post-mutation refresh within one second. The next
    # scoped browser read queues behind it before another deliberate mutation.
    Process.sleep(1_000)
    {%{}, state}
  end

  defp browser_admin do
    admin = super_admin_fixture(%{must_change_password: false})
    {:ok, admin} = Accounts.change_password(admin, %{password: "StrongPass1!"})
    admin
  end

  defp encrypted_licensing_rows do
    Repo.all(
      from config in SystemConfig,
        where: like(config.key, "system.extension.gateway_state.license_v1.%"),
        select: {config.key, config.value}
    )
    |> Map.new(fn {key, ciphertext} -> {key, :crypto.hash(:sha256, ciphertext)} end)
  end

  defp upload_license(view, root, filename) do
    selector = "#intro form"
    assert has_element?(view, selector), surface_text(view, "#intro")
    submit_license_file(view, selector, root, filename)
  end

  defp submit_license_file(view, selector, root, filename) do
    upload =
      file_input(view, selector, upload_input_name(view, selector), [
        %{name: filename, content: File.read!(Path.join(root, filename))}
      ])

    assert render_upload(upload, filename) =~ filename
    view |> form(selector) |> put_submitter("#{selector} button[type=submit]") |> render_submit()
    render_async(view, 2_000)
  end

  defp surface_text(view, selector) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.text()
  end

  defp render_surface(conn, server, user, mounts) do
    live_isolated(conn, Surface,
      session: %{"assigns" => %{server: server, current_user: user, mounts: mounts}}
    )
  end

  defp start_validation_peer(mode \\ :page, selection \\ :native) do
    keys = ~w(zaq.form.standard zaq.field.number zaq.field.password zaq.button.standard)
    keys = if selection == :bound, do: ["zaq.group.stack" | keys], else: keys

    keys =
      if selection == :native,
        do: ~w(zaq.form.inline-file zaq.field.file-picker zaq.button.secondary) ++ keys,
        else: keys

    renderers =
      for key <- keys,
          do: %UiVersionedKey{key: key, version: 1}

    {declarations, slots, placement, name} = validation_placement(mode)

    placement =
      if selection == :native, do: [file_extensions: [".txt"]] ++ placement, else: placement

    manifest = %UiManifest{
      manifest_revision: "validation",
      selected_renderers: renderers,
      providers: [%UiProvider{provider_id: "validation", declarations: declarations}]
    }

    start_controlled_peer(
      %UiDiscover{slots: slots, renderer_offers: renderers},
      placement,
      manifest,
      name,
      selection
    )
  end

  defp validation_placement(:page) do
    declaration = %UiDeclaration{id: "form", title: "Validation", role: :DECLARATION_ROLE_PAGE}
    {[declaration], [], [], nil}
  end

  defp validation_placement(:named_page) do
    {declarations, slots, placement, nil} = validation_placement(:page)
    {declarations, slots, placement, Extension}
  end

  defp validation_placement(:configuration) do
    slot = %UiVersionedKey{key: "system-config.tabs", version: 1}
    contribution = %UiDeclaration{id: "form", role: :DECLARATION_ROLE_CONTRIBUTION, slot: slot}

    tab = %UiDeclaration{
      id: "settings",
      role: :DECLARATION_ROLE_CONFIG_TAB,
      label: "Validation settings",
      contribution_id: "form"
    }

    {[contribution, tab], [slot], [editable_slots: [slot.key]], Extension}
  end

  defp start_controlled_licensing_peer(key \\ "addons.content") do
    slot = %UiVersionedKey{key: key, version: 1}

    renderer_key =
      if key == "dashboard.addons", do: "zaq.display.text", else: "zaq.button.standard"

    renderer = %UiVersionedKey{key: renderer_key, version: 1}
    declaration = %UiDeclaration{id: "content", role: :DECLARATION_ROLE_CONTRIBUTION, slot: slot}

    manifest = %UiManifest{
      manifest_revision: "licensing",
      selected_renderers: [renderer],
      providers: [%UiProvider{provider_id: @licensing, declarations: [declaration]}]
    }

    offers = %UiDiscover{slots: [slot], renderer_offers: [renderer]}

    editable = if key == "dashboard.addons", do: [], else: [key]

    {runtime, gateway} =
      start_controlled_peer(offers, [editable_slots: editable], manifest, Extension)

    {runtime, gateway, manifest}
  end

  defp start_native_outcome_peer do
    slot = %UiVersionedKey{key: "addons.content", version: 1}

    renderers =
      for key <-
            ~w(zaq.button.standard zaq.group.receipted zaq.display.text zaq.display.result-ref),
          do: %UiVersionedKey{key: key, version: 1}

    declaration = %UiDeclaration{
      id: "content",
      role: :DECLARATION_ROLE_CONTRIBUTION,
      slot: slot,
      parameters: [
        %UiBinding{
          id: "manual_selection",
          role: :BINDING_ROLE_PARAMETER,
          value_kind: :UI_VALUE_KIND_BOOLEAN
        }
      ]
    }

    manifest = %UiManifest{
      manifest_revision: "licensing",
      selected_renderers: renderers,
      providers: [%UiProvider{provider_id: "native-test", declarations: [declaration]}]
    }

    offers = %UiDiscover{slots: [slot], renderer_offers: renderers}
    start_controlled_peer(offers, [editable_slots: [slot.key]], manifest, nil)
  end

  defp start_controlled_peer(offers, placement, manifest, name, selection \\ :native) do
    directory = Path.join(System.tmp_dir!(), "zv-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)

    hello = %GatewayHello{
      selected_version: 1,
      capabilities: ~w(health.v1 ui.v1 validation.v1),
      max_envelope_bytes: 65_536
    }

    hello =
      case selection do
        :native ->
          hello

        :bound ->
          %{
            hello
            | capabilities:
                hello.capabilities ++
                  ~w(actions.v1 actions.providers.v1 ui.action-bindings.v1),
              max_envelope_bytes: 262_144,
              action_limits: %{ActionProtocol.offer(262_144) | max_unreceipted_bytes: 4_194_304}
          }
      end

    gateway = ExtensionGateway.start!(directory, hello: {:hello, hello})

    on_exit(fn ->
      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    opts = [name: name, settings: settings, ui_catalog: {offers, placement}]
    runtime = start_supervised!({Extension, opts})

    assert_receive {:gateway_hello, ^gateway, offer}, 2_000
    assert Enum.count(offer.capabilities, &(&1 == "validation.v1")) == 1
    assert_receive {:gateway_ui_request, ^gateway, id, %{operation: {:discover, _}}}, 2_000
    if selection == :bound, do: advertise_bound(gateway)
    push_peer_reply(gateway, id, %UiReply{outcome: {:manifest, manifest}})
    wait_for_catalog(runtime, 250, fn _context -> true end)
    {runtime, gateway}
  end

  defp licensing_mutation_view do
    %UiView{
      manifest_revision: "licensing",
      view_handle: "licensing-content",
      view_revision: "read",
      root_node_id: 1,
      nodes: [
        %UiNode{
          node_id: 1,
          renderer_key: "zaq.button.standard",
          content: %UiContent{label: "Fetch licenses"},
          control: %UiControl{control_handle: "fetch", action: :MUTATE, submit: :NO_SUBMISSION}
        }
      ]
    }
  end

  defp reject_protected_without_refresh(gateway, id) do
    issue = %UiOutcome{
      domain: :OUTCOME_DOMAIN_FIELD,
      binding_id: "secret",
      field_code: :FIELD_CODE_INVALID,
      field_message: "This value is invalid."
    }

    push_peer_reply(gateway, id, %{field_rejection() | field_outcomes: [issue]})
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:error_code, :ERROR_CODE_UNAVAILABLE}})
  end

  defp field_rejection do
    fields =
      for {id, message} <- [
            {"count", "Use a different count."},
            {"secret", "Enter a new access value."}
          ] do
        %UiOutcome{
          domain: :OUTCOME_DOMAIN_FIELD,
          binding_id: id,
          field_code: :FIELD_CODE_INVALID,
          field_message: message
        }
      end

    %UiReply{
      mutation_status: :MUTATION_STATUS_NOT_EXECUTED,
      outcome: {:validation_present, true},
      field_outcomes: fields
    }
  end

  defp fresh_validation_view do
    view = validation_view()
    nodes = List.update_at(view.nodes, -1, &put_in(&1.control.control_handle, "fresh-submit"))
    %{view | view_handle: "fresh-view", view_revision: "second", nodes: nodes}
  end

  defp mount_validation_form(conn, wire, user \\ nil) do
    selection = if wire.action_bindings, do: :bound, else: :native
    {server, gateway} = start_validation_peer(:page, selection)
    mount_peer_form(conn, server, gateway, wire, user)
  end

  defp mount_peer_form(conn, server, gateway, wire, user) do
    user = user || super_admin_fixture(%{must_change_password: false})
    mounts = [%{id: "validation", request: page("validation", "form")}]
    {:ok, view, _html} = render_surface(conn, server, user, mounts)
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000
    push_peer_reply(gateway, render_id, %UiReply{outcome: {:view, wire}})
    render_async(view, 2_000)
    {view, gateway}
  end

  defp submit_validation_form(conn) do
    {view, gateway} = mount_validation_form(conn, validation_view())

    view
    |> form("#validation-main-node-1", %{
      fields: %{"2" => "70000"},
      protected_secret: %{"3" => "sensitive-marker"}
    })
    |> put_submitter("button[type=submit]")
    |> render_submit()

    assert_receive {:gateway_ui_request, ^gateway, interaction_id,
                    %{operation: {:interact, %{submission: {:values, values}}}}},
                   2_000

    assert [%{id: "count", value: %{value: {:integer_value, 70_000}}}] = values.fields
    {view, gateway, interaction_id}
  end

  defp file_view(handle) do
    nodes = [
      %UiNode{
        node_id: 1,
        renderer_key: "zaq.form.inline-file",
        regions: [%UiRegion{name: "body", child_ids: [2, 3]}]
      },
      %UiNode{
        node_id: 2,
        renderer_key: "zaq.field.file-picker",
        content: %UiContent{label: "Choose attachment"},
        binding: %UiBinding{
          id: "attachment",
          role: :BINDING_ROLE_FILE_INPUT,
          extension: ".txt",
          max_bytes: 256,
          required: true
        }
      },
      %UiNode{
        node_id: 3,
        renderer_key: "zaq.button.secondary",
        content: %UiContent{label: "Import"},
        control: %UiControl{
          control_handle: "submit-#{handle}",
          action: :MUTATE,
          submit: :FORM_FILE
        }
      }
    ]

    %{validation_view() | nodes: nodes, view_handle: handle}
  end

  defp advertise_bound(gateway, revision \\ 1) do
    schema = %{type: "object", properties: %{}, required: [], additionalProperties: false}
    fields = Map.new(~w(quantity ceiling count), &{&1, %{type: "integer"}})

    action = %V1.ActionDescription{
      metadata: %V1.ActionMetadata{
        key: "gateway.validation.save",
        version: "1",
        name: "Save",
        description: "Save counts"
      },
      provider_access: :PROVIDER_ACCESS_MUTATING,
      input_schema_json:
        Jason.encode!(%{schema | properties: fields, required: ~w(quantity ceiling)}),
      output_schema_json: Jason.encode!(schema)
    }

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      protocol_version: 1,
      request_id: Ecto.UUID.generate(),
      payload:
        {:gateway_action_catalog,
         %V1.GatewayActionCatalog{revision: revision, actions: [action], authoritative: true}}
    })
  end

  defp bound_view(handle) do
    [form, number, _, button] = validation_view().nodes

    root = %UiNode{
      node_id: 9,
      renderer_key: "zaq.group.stack",
      regions: [%UiRegion{name: "body", child_ids: [1, 5]}]
    }

    nodes =
      Enum.flat_map([1, 5], fn id ->
        [
          %{
            form
            | node_id: id,
              regions: [%UiRegion{name: "body", child_ids: [id + 1, id + 2, id + 3]}]
          },
          %{number | node_id: id + 1},
          %{
            number
            | node_id: id + 2,
              binding: %{number.binding | id: "limit"},
              content: %UiContent{label: "Limit"}
          },
          %{
            button
            | node_id: id + 3,
              control: %{button.control | control_handle: "#{handle}-#{id}"}
          }
        ]
      end)

    triggers =
      for id <- [4, 8] do
        %V1.UiActionTrigger{
          control_node_id: id,
          action: %V1.UiActionSelector{key: "gateway.validation.save", version: "1"},
          arguments: [
            %V1.UiActionArgument{binding_id: "count", argument: "quantity"},
            %V1.UiActionArgument{binding_id: "limit", argument: "ceiling"}
          ]
        }
      end

    %UiView{
      manifest_revision: "validation",
      view_handle: handle,
      view_revision: handle,
      root_node_id: 9,
      nodes: [root | nodes],
      action_bindings: %V1.UiActionBindings{provider_catalog_revision: 1, triggers: triggers}
    }
  end

  defp submit_bound_form(conn) do
    {view, gateway} = mount_validation_form(conn, bound_view("original"))
    {view, gateway, submit_bound(view, gateway, "70")}
  end

  defp send_bound_values(view, value) do
    view
    |> form("#validation-main-node-5", %{"provider_action_fields" => %{"6" => value, "7" => "40"}})
    |> put_submitter("#validation-main-node-5 button[type=submit]")
    |> render_submit()
  end

  defp submit_bound(view, gateway, value) do
    send_bound_values(view, value)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: id,
                      payload:
                        {:provider_action_request,
                         %{operation: {:execute, %{arguments_json: json}}}}
                    }},
                   2_000

    assert Jason.decode!(json) == %{"quantity" => String.to_integer(value), "ceiling" => 40}
    id
  end

  defp reject_bound(gateway, id, arguments),
    do: reply_bound(gateway, id, 1, bound_failure(arguments))

  defp bound_failure(arguments) do
    issues =
      for name <- arguments,
          do: %V1.ActionArgumentIssue{argument: name, message: "Check #{name}."}

    {:failure,
     %V1.ActionFailure{
       code: :INVALID_ARGUMENT,
       effects_may_have_occurred: false,
       safe_message: "Private diagnostic",
       argument_issues: issues
     }}
  end

  defp push_bound(gateway, id, sequence, outcome) do
    ExtensionGateway.push(gateway, %GatewayEnvelope{
      protocol_version: 1,
      request_id: id,
      payload: {:provider_action_reply, %V1.ActionReply{sequence: sequence, outcome: outcome}}
    })
  end

  defp reply_bound(gateway, id, sequence, outcome) do
    push_bound(gateway, id, sequence, outcome)

    assert_receive {:gateway_provider_frame, ^gateway,
                    %{
                      request_id: ^id,
                      payload: {:provider_action_receipt, %{sequence: ^sequence}}
                    }},
                   2_000
  end

  defp validation_view do
    form = %UiNode{
      node_id: 1,
      renderer_key: "zaq.form.standard",
      regions: [%UiRegion{name: "body", child_ids: [2, 3, 4]}]
    }

    number = %UiNode{
      node_id: 2,
      renderer_key: "zaq.field.number",
      content: %UiContent{label: "Count"},
      binding: %UiBinding{
        id: "count",
        role: :BINDING_ROLE_VALUE_INPUT,
        value_kind: :UI_VALUE_KIND_INTEGER
      }
    }

    secret = %UiNode{
      node_id: 3,
      renderer_key: "zaq.field.password",
      content: %UiContent{label: "Access value"},
      binding: %UiBinding{
        id: "secret",
        role: :BINDING_ROLE_VALUE_INPUT,
        value_kind: :UI_VALUE_KIND_STRING,
        confidential: true
      }
    }

    submit = %UiNode{
      node_id: 4,
      renderer_key: "zaq.button.standard",
      content: %UiContent{label: "Submit"},
      control: %UiControl{control_handle: "submit", action: :MUTATE, submit: :FORM_VALUES}
    }

    %UiView{
      manifest_revision: "validation",
      view_handle: "validation-view",
      view_revision: "first",
      root_node_id: 1,
      nodes: [form, number, secret, submit]
    }
  end

  defp push_peer_reply(gateway, id, reply) do
    ExtensionGateway.push(gateway, %GatewayEnvelope{
      protocol_version: 1,
      request_id: id,
      payload: {:ui_reply, reply}
    })
  end

  defp upload_input_name(view, form) do
    [name] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{form} input[type=file]")
      |> LazyHTML.attribute("name")

    name
  end

  defp start_gateway(offers, checkpoint \\ :inventory) do
    {server, _gateway, _root} = start_peer(offers, checkpoint)
    server
  end

  defp start_named_inventory, do: start_named_peer(:inventory)

  defp start_named_peer(checkpoint, opts \\ []) do
    suspend_default_extension()
    start_peer(Renderer.offers(), checkpoint, Extension, opts)
  end

  defp suspend_default_extension do
    :ok = Supervisor.terminate_child(Zaq.Engine.Supervisor, Extension)

    on_exit(fn ->
      assert {:ok, _} = Supervisor.restart_child(Zaq.Engine.Supervisor, Extension)
    end)
  end

  defp start_peer(offers, checkpoint, name \\ nil, opts \\ []) do
    root = Path.join(System.tmp_dir!(), "znb-#{System.unique_integer([:positive])}")
    {fixture, test} = fixture(checkpoint)

    gateway =
      Rust.start!(root,
        binary: System.fetch_env!(fixture),
        args: ["--ignored", "--exact", test, "--nocapture"],
        env:
          if(Keyword.get(opts, :menu_fixture?), do: [{~c"ZAQ_UI_MENU_FIXTURE", ~c"1"}], else: []),
        notify: self()
      )

    on_exit(fn ->
      Rust.stop(gateway)
      File.rm_rf!(root)
    end)

    if checkpoint == :licensing_fetch,
      do: configure_test_portal(root, Keyword.fetch!(opts, :portal_mode))

    if Keyword.get(opts, :seed?, true), do: seed_peer(checkpoint, root)

    slots =
      ~w(addons.intro.actions addons.content addons.drawer dashboard.addons system-config.tabs)

    discover = %UiDiscover{
      slots: for(key <- slots, do: %UiVersionedKey{key: key, version: 1}),
      renderer_offers: offers
    }

    placement = [
      sections: ["system"],
      icons: ["settings"],
      drawer_slots: ["addons.drawer"],
      editable_slots: editable_slots(checkpoint),
      file_extensions: [".zaqlic"]
    ]

    ui_catalog =
      if Keyword.get(opts, :menu_offers?),
        do: Placements.discovery(offers),
        else: {discover, placement}

    server =
      start_supervised!(
        {Extension, name: name, settings: [shared_root: root], ui_catalog: ui_catalog},
        id: root
      )

    wait_for_catalog(server, 250, fn _context -> true end)
    {server, gateway, root}
  end

  defp editable_slots(:combined), do: ~w(addons.intro.actions addons.content system-config.tabs)

  defp editable_slots(mode) when mode in [:licensing, :licensing_fetch, :licensing_history],
    do: ~w(addons.intro.actions addons.content)

  defp editable_slots(_checkpoint), do: ["system-config.tabs"]

  defp fixture(:inventory), do: {"GATEWAY_UI_INVENTORY_FIXTURE", "zaq_ui_inventory_fixture"}

  defp fixture(:interactions) do
    {"GATEWAY_UI_INTERACTIONS_FIXTURE",
     "ui_tests::scoped_tests::checkpoint::zaq_ui_interactions_fixture"}
  end

  defp fixture(:licensing) do
    {"GATEWAY_UI_LICENSING_FIXTURE", "enrollment_tests::licensing_ui::zaq_ui_licensing_fixture"}
  end

  defp fixture(:licensing_fetch) do
    {"GATEWAY_UI_LICENSING_FETCH_FIXTURE",
     "enrollment_tests::licensing_ui::zaq_ui_licensing_fetch_fixture"}
  end

  defp fixture(:licensing_history) do
    {"GATEWAY_UI_LICENSING_HISTORY_FIXTURE",
     "enrollment_tests::licensing_ui::zaq_ui_licensing_history_fixture"}
  end

  defp fixture(:combined) do
    {"GATEWAY_UI_COMBINED_FIXTURE", "enrollment_tests::licensing_ui::zaq_ui_combined_fixture"}
  end

  defp configure_test_portal(root, mode) do
    origin = File.read!(Path.join(root, "portal-origin"))
    assert %URI{scheme: "https", host: "127.0.0.1", port: port} = URI.parse(origin)
    assert port in 1..65_535

    old_url = Application.fetch_env(:zaq, :user_portal_base_url)
    old_req = Req.default_options()

    on_exit(fn ->
      Req.default_options(old_req)

      case old_url do
        {:ok, url} -> Application.put_env(:zaq, :user_portal_base_url, url)
        :error -> Application.delete_env(:zaq, :user_portal_base_url)
      end
    end)

    ca = String.to_charlist(Path.join(root, "portal-ca.pem"))
    Application.put_env(:zaq, :user_portal_base_url, origin <> "/" <> mode)
    Req.default_options(connect_options: [transport_opts: [cacertfile: ca, verify: :verify_peer]])

    assert {:ok, _} = SystemSettings.set_config("outbound_http.enabled", true)
    assert {:ok, _} = SystemSettings.set_config("outbound_http.block_loopback", false)

    assert {:ok, _} =
             SystemSettings.set_config("outbound_http.allowed_ports", Jason.encode!([port]))

    assert {:ok, ["POST"]} = SystemSettings.replace_http_allowed_methods(["POST"])
  end

  defp seed_peer(checkpoint, root)
       when checkpoint in [:licensing, :licensing_fetch, :licensing_history, :combined] do
    write_gateway_setting("portal_enrollment_v1", File.read!(Path.join(root, "enrollment.json")))

    if checkpoint == :licensing_history do
      settings = root |> Path.join("history-settings.json") |> File.read!() |> Jason.decode!()
      {head, blobs} = Map.pop!(settings, "license_v1.head")
      assert map_size(blobs) == 21

      Enum.each(blobs, fn {"license_v1.blob." <> _ = key, value} ->
        write_gateway_setting(key, value)
      end)

      write_gateway_setting("license_v1.head", head)
    end
  end

  defp seed_peer(_checkpoint, _root), do: :ok

  defp write_gateway_setting(key, value) do
    assert {:ok, %{}} =
             WriteSetting.run(
               %{key: key, encrypted: true, value: value},
               %{settings_prefix: "system.extension.gateway_state."}
             )
  end

  defp wait_for_gateway_outage(_server, 0), do: flunk("Gateway did not report the outage")

  defp wait_for_gateway_outage(server, attempts) do
    case Extension.snapshot(server: server) do
      %{status: status} when status in [:error, :unreachable] ->
        :ok

      _checking ->
        Process.sleep(20)
        wait_for_gateway_outage(server, attempts - 1)
    end
  end

  defp wait_for_catalog(_server, 0, _ready?), do: flunk("Gateway did not install its catalog")

  defp wait_for_catalog(server, attempts, ready?) do
    with {:ok, context, _catalog} <- Extension.ui_catalog(server: server),
         true <- ready?.(context) do
      :ok
    else
      _error ->
        Process.sleep(20)
        wait_for_catalog(server, attempts - 1, ready?)
    end
  end

  defp await_gateway(gateway, marker, previous \\ "") do
    receive do
      {:gateway_binary_output, ^gateway, output} ->
        output = previous <> output
        if not String.contains?(output, marker), do: await_gateway(gateway, marker, output)
    after
      2_000 -> flunk("Gateway did not report #{marker}")
    end
  end

  defp svg_paths(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("svg path")
    |> LazyHTML.attribute("d")
  end

  defp page(provider, page_id) do
    %{surface: :page, target: %UiTarget{provider_id: provider, destination: {:page_id, page_id}}}
  end

  defp slot(key, contribution, provider \\ @inventory) do
    %{
      surface: {:slot, key},
      target: %UiTarget{provider_id: provider, destination: {:contribution_id, contribution}}
    }
  end
end
