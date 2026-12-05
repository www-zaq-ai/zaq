defmodule ZaqWeb.Live.BO.System.GatewayEnrollmentLiveTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.ActionProtocol

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionReceipt,
    ActionRequest,
    EnrollmentError,
    EnrollmentProgress,
    EnrollmentPublicIdentity,
    EnrollmentReply,
    ExecuteAction,
    GatewayEnvelope,
    GatewayHello,
    ManualRequestFile
  }

  alias Zaq.{Event, ExtensionGateway, NodeRouter}
  alias Zaq.System.EnrollmentState

  @fingerprint String.duplicate("ab", 48)
  @portal_url "https://portal.example.test"

  setup context do
    directory = Path.join(System.tmp_dir!(), "ze-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)
    capabilities = ~w(health.v1 actions.v1 actions.execution-timeout.v1 enrollment.v1)

    capabilities =
      if context[:manual] do
        assert :ok = EnrollmentState.activate(:fresh, :protected)
        put_config(:gateway_enrollment_store_mode, :protected)

        capabilities ++
          ~w(enrollment.state.cas.v1 enrollment.manual.v1 enrollment.closure.auto.v1)
      else
        capabilities
      end

    hello = %GatewayHello{
      selected_version: 1,
      capabilities: capabilities,
      max_envelope_bytes: 65_536,
      action_limits: ActionProtocol.offer(65_536)
    }

    gateway = ExtensionGateway.start!(directory, hello: {:hello, hello})
    runtime = start_supervised!({Extension, name: nil, settings: settings})
    put_config(:extension_runtime, runtime)
    put_config(:user_portal_base_url, @portal_url)

    on_exit(fn ->
      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    assert_receive {:gateway_request, ^gateway, _, _}, 2_000
    %{gateway: gateway}
  end

  @tag :manual
  test "transfers exact Portal fixture bytes and starts a guarded attempt after closure",
       %{conn: conn, gateway: gateway} do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})

    assert %{"found" => false} = action(gateway, "system.read_enrollment_state", %{})

    assert %{"revision" => "1"} =
             action(gateway, "system.compare_and_write_enrollment_state", %{
               expected_revision: nil,
               state: "{}"
             })

    fixture =
      "test/fixtures/gateway_enrollment/manual-v1.json"
      |> File.read!()
      |> Jason.decode!()

    installation = fixture["installation_id"]
    token = fixture["token"]
    artifact = Base.url_decode64!(fixture["request_artifact"], padding: false)
    closure = fixture["closure"]

    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}
    reply(gateway, id, :PREPARED, identity: identity())
    assert render_async(view) =~ "Manual (two files)"

    view
    |> form("#gateway-enrollment-start", %{
      "mode" => "manual",
      "installation_id" => installation,
      "token" => token
    })
    |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:begin_manual, request}}
    operation = request.operation_id
    assert request.token == token
    assert is_nil(request.expected_previous_operation_id)

    progress = [
      operation_id: operation,
      identity: identity(),
      installation_id: installation,
      mode: :MANUAL
    ]

    reply(gateway, id, :MANUAL_REQUEST_READY, progress)
    assert render_async(view) =~ "Request ready"
    refute render(view) =~ token
    refute has_element?(view, "#gateway-enrollment-resume")

    download = Task.async(fn -> get(conn, "/bo/gateway-enrollment/#{operation}/request") end)

    assert_receive {:gateway_enrollment_request, ^gateway, id,
                    {:download_manual_request, %{operation_id: ^operation}}}

    reply_outcome(
      gateway,
      id,
      {:manual_request_file, %ManualRequestFile{operation_id: operation, artifact: artifact}}
    )

    downloaded = Task.await(download)
    assert response(downloaded, 200) == artifact
    assert get_resp_header(downloaded, "cache-control") == ["private, no-store"]

    upload =
      file_input(view, "#gateway-enrollment-import", :enrollment_response, [
        %{
          name: "gateway-enrollment-response.zaq",
          content: closure,
          type: "application/octet-stream"
        }
      ])

    assert render_upload(upload, "gateway-enrollment-response.zaq") =~ "Import Portal response"
    view |> form("#gateway-enrollment-import") |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id,
                    {:import_enrollment_result, result}}

    assert result.operation_id == operation
    assert result.artifact == closure
    reply(gateway, id, :CLOSED, progress)
    assert render_async(view) =~ "Enrollment attempt closed"

    view
    |> form("#gateway-enrollment-start", %{
      "mode" => "automatic",
      "installation_id" => installation,
      "token" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    })
    |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:start, guarded}}
    assert guarded.expected_previous_operation_id == operation
    refute guarded.operation_id == operation
    reply(gateway, id, :PENDING, operation_id: guarded.operation_id)
    assert render_async(view) =~ "Enrollment accepted"
  end

  test "an administrator prepares, submits once, and resumes the saved attempt", context do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(context.conn, %{user_id: user.id})
    gateway = context.gateway
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}
    reply(gateway, id, :UNPREPARED)
    assert render_async(view) =~ "Identity not prepared"

    view |> element("#gateway-enrollment-prepare") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:prepare, _}}
    reply(gateway, id, :PREPARED, identity: identity())
    assert render_async(view) =~ @fingerprint
    assert render(view) =~ @portal_url

    installation = Ecto.UUID.generate()
    token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    view
    |> form("#gateway-enrollment-start", %{"installation_id" => installation, "token" => token})
    |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:start, request}}
    assert request.token == token
    assert request.installation_id == installation
    refute render(view) =~ token
    refute has_element?(view, "#gateway-enrollment-start")

    render_submit(view, "start", %{
      "operation_id" => request.operation_id,
      "installation_id" => installation,
      "token" => token
    })

    refute_receive {:gateway_enrollment_request, ^gateway, _, {:start, _}}

    reply(gateway, id, :PENDING,
      identity: identity(),
      operation_id: request.operation_id,
      installation_id: installation
    )

    assert render_async(view) =~ "Enrollment accepted"

    view |> element("#gateway-enrollment-status") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}
    reply(gateway, id, :OUTCOME_UNKNOWN, identity: identity(), operation_id: request.operation_id)
    assert render_async(view) =~ "Portal outcome unknown"

    view |> element("#gateway-enrollment-resume") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:resume, resume}}
    assert resume.operation_id == request.operation_id
    reply(gateway, id, :ENROLLED, identity: identity(), operation_id: request.operation_id)
    assert render_async(view) =~ "Enrolled"
    refute has_element?(view, "#gateway-enrollment-start")
  end

  test "a non-super-admin cannot open the page or send an enrollment event", context do
    user = admin_fixture(%{must_change_password: false})
    conn = init_test_session(context.conn, %{user_id: user.id})

    assert {:error, {:redirect, %{to: "/bo/system-config"}}} =
             live(conn, "/bo/gateway-enrollment")

    assert %{request: nil, response: {:error, :unauthorized}} =
             %{operation: :prepare}
             |> Event.new(:engine,
               actor: %{user_id: user.id},
               opts: [action: :extension_enrollment, confidential: true]
             )
             |> NodeRouter.dispatch()

    refute_receive {:gateway_enrollment_request, _, _, _}
  end

  test "a page opened during Gateway recovery waits for the operator to check status",
       context do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(context.conn, %{user_id: user.id})
    gateway = context.gateway
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: id,
      protocol_version: 1,
      payload:
        {:enrollment_reply,
         %EnrollmentReply{outcome: {:error, %EnrollmentError{code: :UNAVAILABLE}}}}
    })

    assert render_async(view) =~ "Gateway is unavailable"
    refute_receive {:gateway_enrollment_request, ^gateway, _, _}, 2_100

    view |> element("#gateway-enrollment-status") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, retry, {:status, _}}
    assert retry != id

    reply(gateway, retry, :OUTCOME_UNKNOWN,
      identity: identity(),
      operation_id: Ecto.UUID.generate()
    )

    assert render_async(view) =~ "Portal outcome unknown"
    assert has_element?(view, "#gateway-enrollment-resume")
  end

  test "a rejected attempt accepts corrected details with the same prepared identity", context do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(context.conn, %{user_id: user.id})
    gateway = context.gateway
    previous_operation = Ecto.UUID.generate()
    previous_installation = Ecto.UUID.generate()
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}

    reply(gateway, id, :REJECTED,
      identity: identity(),
      operation_id: previous_operation,
      installation_id: previous_installation,
      failure: %EnrollmentError{code: :PORTAL_AUTHENTICATION}
    )

    assert render_async(view) =~ @fingerprint

    assert has_element?(
             view,
             ~s(#gateway-enrollment-start input[name="installation_id"][value="#{previous_installation}"])
           )

    refute has_element?(
             view,
             "#gateway-enrollment-start input[name=token][value]:not([value=''])"
           )

    corrected_installation = Ecto.UUID.generate()
    fresh_token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    view
    |> form("#gateway-enrollment-start", %{
      "installation_id" => corrected_installation,
      "token" => "invalid"
    })
    |> render_submit()

    assert render_async(view) =~ "Check the installation ID and the one-time token format."
    assert has_element?(view, "#gateway-enrollment-start")
    refute_received {:gateway_enrollment_request, ^gateway, _, {:start, _}}

    view
    |> form("#gateway-enrollment-start", %{
      "installation_id" => corrected_installation,
      "token" => fresh_token
    })
    |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:start, request}}
    assert request.operation_id != previous_operation
    assert request.installation_id == corrected_installation
    assert request.token == fresh_token
    refute render(view) =~ fresh_token

    reply(gateway, id, :OUTCOME_UNKNOWN,
      identity: identity(),
      operation_id: request.operation_id,
      installation_id: corrected_installation,
      failure: %EnrollmentError{code: :PORTAL_AUTHENTICATION}
    )

    assert render_async(view) =~ "Portal rejected authorization"
    assert has_element?(view, "#gateway-enrollment-resume")
    refute has_element?(view, "#gateway-enrollment-start")
    refute_receive {:gateway_enrollment_request, ^gateway, _, _}, 2_100
  end

  defp identity do
    %EnrollmentPublicIdentity{public_key: :binary.copy(<<0>>, 1_952), fingerprint: @fingerprint}
  end

  defp reply(gateway, request_id, phase, fields \\ []) do
    progress = struct!(EnrollmentProgress, [{:phase, phase} | fields])
    reply_outcome(gateway, request_id, {:progress, progress})
  end

  defp reply_outcome(gateway, request_id, outcome) do
    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: request_id,
      protocol_version: 1,
      payload: {:enrollment_reply, %EnrollmentReply{outcome: outcome}}
    })
  end

  defp action(gateway, key, params) do
    id = Ecto.UUID.generate()

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: id,
      protocol_version: 1,
      payload:
        {:action_request,
         %ActionRequest{
           timeout_ms: 5_000,
           operation:
             {:execute,
              %ExecuteAction{key: key, arguments_json: Jason.encode!(params), mode: :SYNC}}
         }}
    })

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: sequence, outcome: {:result_json, json}}},
                   2_000

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: id,
      protocol_version: 1,
      payload: {:action_receipt, %ActionReceipt{sequence: sequence}}
    })

    Jason.decode!(json)
  end

  defp put_config(key, value) do
    previous = Application.fetch_env(:zaq, key)
    Application.put_env(:zaq, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:zaq, key, value)
        :error -> Application.delete_env(:zaq, key)
      end
    end)
  end
end
