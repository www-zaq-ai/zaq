defmodule Zaq.Engine.ExtensionApiTest do
  use Zaq.DataCase, async: true

  import Zaq.AccountsFixtures

  alias Zaq.Accounts
  alias Zaq.Accounts.User
  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Health

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    GatewayHello,
    UiContent,
    UiControl,
    UiDeclaration,
    UiDiscover,
    UiManifest,
    UiNode,
    UiProvider,
    UiReply,
    UiTarget,
    UiVersionedKey,
    UiView
  }

  alias Zaq.Event
  alias Zaq.ExtensionGateway
  alias Zaq.NodeRouter
  alias Zaq.Repo

  test "authenticated confidential Engine Event returns only a connectivity snapshot" do
    user = user_fixture()
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})

    event =
      Event.new(%{}, :engine,
        actor: %{user_id: user.id},
        opts: [action: :extension_health, confidential: true]
      )

    assert %{response: {:ok, %Health{status: :unconfigured}}} = NodeRouter.dispatch(event)
  end

  test "missing actor, deleted actor and non-confidential reads cannot inspect health" do
    for actor <- [nil, %{}, %{person_id: nil}, %{user_id: -1}] do
      event =
        Event.new(%{}, :engine,
          actor: actor,
          opts: [action: :extension_health, confidential: true]
        )

      assert %{response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
    end

    user = user_fixture()
    {:ok, user} = Accounts.change_password(user, %{password: "StrongPass1!"})
    event = Event.new(%{}, :engine, actor: %{user_id: user.id}, opts: [action: :extension_health])
    assert %{response: {:error, :unauthorized}} = NodeRouter.dispatch(event)
  end

  test "the pending bootstrap super admin can read only Connect health" do
    Repo.delete_all(User)
    role = Repo.get_by!(Accounts.Role, name: "super_admin")
    admin = Repo.insert!(%User{username: "admin", role_id: role.id, password_hash: "bootstrap"})

    read = fn request, action, actor, confidential ->
      request
      |> Event.new(:engine, actor: actor, opts: [action: action, confidential: confidential])
      |> NodeRouter.dispatch()
      |> Map.fetch!(:response)
    end

    actor = %{user_id: admin.id}
    request = %{purpose: :portal_connect}

    assert {:ok, %Health{}} = read.(request, :extension_health, actor, true)
    assert {:error, :unauthorized} = read.(request, :extension_health, actor, false)
    assert {:error, :unauthorized} = read.(request, :extension_health, %{user_id: -1}, true)
    assert {:error, :unauthorized} = read.(%{}, :extension_health, actor, true)

    for operation <- [:status, :prepare, :start] do
      assert {:error, :unauthorized} =
               read.(%{operation: operation}, :extension_enrollment, actor, true)
    end

    assert {:ok, _} = Accounts.change_password(admin, %{password: "StrongPass1!"})
    assert {:error, :unauthorized} = read.(request, :extension_health, actor, true)
  end

  test "license operations require a fresh super admin identity and a confidential event" do
    admin = super_admin_fixture(%{must_change_password: false})
    user = user_fixture(%{must_change_password: false})

    for {actor, confidential?} <- [
          {%{user_id: admin.id}, false},
          {%{user_id: user.id, skip_permissions: true}, true},
          {%{person_id: nil}, true}
        ],
        operation <- [:list, :inspect, :upload, :fetch] do
      event =
        Event.new(%{operation: operation}, :engine,
          actor: actor,
          opts: [action: :extension_licensing, confidential: confidential?]
        )

      assert %{response: {:error, :unauthorized}, request: nil} = NodeRouter.dispatch(event)
    end

    event =
      Event.new(%{operation: :activate}, :engine,
        actor: %{user_id: admin.id},
        opts: [action: :extension_licensing, confidential: true]
      )

    assert %{response: {:error, :invalid_argument}, request: nil} = NodeRouter.dispatch(event)
  end

  test "UI catalog and direct render require a current super admin and a trusted BO session" do
    admin = super_admin_fixture(%{must_change_password: false})
    user = user_fixture(%{must_change_password: false})

    actor = %{
      user_id: admin.id,
      bo_session_nonce: admin.bo_session_nonce,
      ui_session: Ecto.UUID.generate()
    }

    for {identity, confidential?} <- [
          {nil, true},
          {%{person_id: nil, skip_permissions: true}, true},
          {%{actor | user_id: user.id}, true},
          {Map.delete(actor, :ui_session), true},
          {%{actor | bo_session_nonce: Ecto.UUID.generate()}, true},
          {actor, false}
        ],
        operation <- [:catalog, :render, :interact] do
      assert %{response: {:error, :unauthorized}, request: nil} =
               dispatch_ui(operation, identity, confidential?)
    end

    assert %{response: {:error, reason}, request: nil} = dispatch_ui(:catalog, actor, true)
    assert reason in [:unavailable, :unsupported]

    Repo.update!(Ecto.Changeset.change(admin, role_id: user.role_id))

    assert %{response: {:error, :unauthorized}, request: nil} =
             dispatch_ui(:catalog, actor, true)
  end

  test "a dispatched mutation does not disclose its receipt after role loss" do
    directory = Path.join(System.tmp_dir!(), "zue-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)

    gateway =
      ExtensionGateway.start!(directory,
        hello:
          {:hello,
           %GatewayHello{
             selected_version: 1,
             capabilities: ~w(health.v1 ui.v1),
             max_envelope_bytes: 65_536
           }}
      )

    on_exit(fn ->
      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    renderer = %UiVersionedKey{key: "zaq.button.standard", version: 1}
    topic = Extension.ui_catalog_topic()
    Phoenix.PubSub.subscribe(Zaq.PubSub, topic)

    runtime =
      start_supervised!({
        Extension,
        name: nil, settings: settings, ui_catalog: {%UiDiscover{renderer_offers: [renderer]}, []}
      })

    assert_receive {:gateway_ui_request, ^gateway, discover, %{operation: {:discover, _}}}, 2_000
    page = %UiDeclaration{id: "page", role: :DECLARATION_ROLE_PAGE, title: "Test"}

    manifest = %UiManifest{
      manifest_revision: "manifest",
      selected_renderers: [renderer],
      providers: [%UiProvider{provider_id: "inventory", declarations: [page]}]
    }

    push_ui_reply(gateway, discover, %UiReply{outcome: {:manifest, manifest}})
    assert_receive {:extension_ui_catalog_changed, ^runtime}, 2_000

    admin = super_admin_fixture(%{must_change_password: false})

    actor = %{
      user_id: admin.id,
      bo_session_nonce: admin.bo_session_nonce,
      ui_session: Ecto.UUID.generate()
    }

    target = %UiTarget{provider_id: "inventory", destination: {:page_id, "page"}}
    render = %{operation: :render, surface: :page, target: target}
    request = Task.async(fn -> dispatch_ui_request(runtime, render, actor) end)
    assert_receive {:gateway_ui_request, ^gateway, render_id, %{operation: {:render, _}}}, 2_000

    button = %UiNode{
      node_id: 1,
      renderer_key: renderer.key,
      content: %UiContent{label: "Submit"},
      control: %UiControl{control_handle: "submit", action: :MUTATE, submit: :NO_SUBMISSION}
    }

    view = %UiView{
      manifest_revision: "manifest",
      view_handle: "view",
      view_revision: "revision",
      root_node_id: 1,
      nodes: [button]
    }

    push_ui_reply(gateway, render_id, %UiReply{outcome: {:view, view}})
    assert %{response: {:ok, %{instance: instance}}} = Task.await(request)
    activate = %{operation: :interact, instance: instance, gesture: {:node, 1}}
    mutation = Task.async(fn -> dispatch_ui_request(runtime, activate, actor) end)
    assert_receive {:gateway_ui_request, ^gateway, id, %{operation: {:interact, _}}}, 2_000

    staff = user_fixture(%{must_change_password: false})
    assert {:ok, _} = Accounts.update_user(admin, %{role_id: staff.role_id})

    push_ui_reply(gateway, id, %UiReply{
      mutation_status: :MUTATION_STATUS_APPLIED,
      outcome: {:ack, true}
    })

    assert %{response: {:error, :unauthorized}, request: nil} = Task.await(mutation)
  end

  defp push_ui_reply(gateway, id, reply) do
    ExtensionGateway.push(gateway, %GatewayEnvelope{
      protocol_version: 1,
      request_id: id,
      payload: {:ui_reply, reply}
    })
  end

  defp dispatch_ui_request(runtime, request, actor) do
    request
    |> Event.new(:engine,
      actor: actor,
      opts: [action: :extension_ui, confidential: true, server: runtime]
    )
    |> NodeRouter.dispatch()
  end

  defp dispatch_ui(operation, actor, confidential?) do
    %{operation: operation}
    |> Event.new(:engine,
      actor: actor,
      opts: [action: :extension_ui, confidential: confidential?]
    )
    |> NodeRouter.dispatch()
  end
end
