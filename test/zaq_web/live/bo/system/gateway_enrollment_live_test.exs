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

  @fingerprint String.duplicate("ab", 48)
  @portal_url "https://portal.example.test"

  setup context do
    directory = Path.join(System.tmp_dir!(), "ze-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)
    capabilities = ~w(health.v1 actions.v1 actions.execution-timeout.v1 enrollment.v1)

    capabilities =
      if context[:manual] do
        capabilities ++ ["enrollment.manual.v1"]
      else
        capabilities
      end

    capabilities =
      if context[:manual] && Map.get(context, :automatic_closure, true) do
        capabilities ++ ["enrollment.closure.auto.v1"]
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
  test "transfers exact Portal fixture bytes and replaces a closed attempt in Manual mode",
       %{conn: conn, gateway: gateway} do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})

    setting = %{key: "portal_enrollment_v1", decrypt: true}
    state = "gateway-owned opaque state"
    assert %{"found" => false} = action(gateway, "system.read_setting", setting)

    assert %{} ==
             action(gateway, "system.write_setting", %{
               key: setting.key,
               value: state,
               encrypted: true
             })

    assert %{"found" => true, "value" => ^state} =
             action(gateway, "system.read_setting", setting)

    assert %{"found" => true, "value" => ciphertext} =
             action(gateway, "system.read_setting", %{setting | decrypt: false})

    assert String.starts_with?(ciphertext, "enc:")
    refute ciphertext =~ state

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
    assert has_element?(view, "dd", "Manual (two files)")
    refute has_element?(view, "input[name=mode]")

    view
    |> form("#gateway-enrollment-start", %{
      "installation_id" => installation,
      "token" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    })
    |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:begin_manual, guarded}}
    assert guarded.expected_previous_operation_id == operation
    refute guarded.operation_id == operation

    reply(
      gateway,
      id,
      :MANUAL_REQUEST_READY,
      Keyword.put(progress, :operation_id, guarded.operation_id)
    )

    assert render_async(view) =~ "Request ready"
  end

  @tag manual: true, automatic_closure: false
  test "a saved closed attempt can be replaced manually without automatic closure",
       %{conn: conn, gateway: gateway} do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})
    operation = Ecto.UUID.generate()
    installation = Ecto.UUID.generate()
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}

    reply(gateway, id, :CLOSED,
      operation_id: operation,
      installation_id: installation,
      mode: :MANUAL,
      identity: identity()
    )

    assert render_async(view) =~ "Enrollment attempt closed"
    refute has_element?(view, "input[name=mode]")

    view
    |> form("#gateway-enrollment-start", %{
      "installation_id" => installation,
      "token" => Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    })
    |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:begin_manual, request}}
    assert request.expected_previous_operation_id == operation
    refute request.operation_id == operation

    reply(gateway, id, :MANUAL_REQUEST_READY,
      operation_id: request.operation_id,
      installation_id: installation,
      mode: :MANUAL,
      identity: identity()
    )

    assert render_async(view) =~ "Request ready"
    assert has_element?(view, "#gateway-enrollment-import")
  end

  @tag manual: true, automatic_closure: false
  test "a rejected automatic attempt explains the guard requirement without offering Manual",
       %{conn: conn, gateway: gateway} do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}

    reply(gateway, id, :REJECTED,
      operation_id: Ecto.UUID.generate(),
      installation_id: Ecto.UUID.generate(),
      mode: :AUTOMATIC,
      identity: identity()
    )

    assert render_async(view) =~ "has not enabled guarded automatic retries"
    assert has_element?(view, "dd", "Automatic")
    assert has_element?(view, "#gateway-enrollment-status")
    refute has_element?(view, "#gateway-enrollment-start")
    refute has_element?(view, "input[name=mode]")
  end

  @tag :manual
  test "selects a .zaq response and displays Enrolled only after Gateway confirms import",
       %{conn: conn, gateway: gateway} do
    {view, progress} = open_manual_attempt(conn, gateway)
    assert has_element?(view, "#gateway-enrollment-import input[type=file][accept='.zaq']")
    assert has_element?(view, "#gateway-enrollment-import button", "Choose response file")
    assert has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")

    # The Extension test peer stands in for Gateway's signature verification.
    artifact = "header.binding.signature"
    name = "gateway-enrollment-response.ZAQ"
    upload = response_file(view, name, artifact)
    assert render_upload(upload, name) =~ name
    refute has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")

    view |> element("button[aria-label='Remove #{name}']") |> render_click()
    refute render(view) =~ name
    assert has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")
    assert render_click(view, "remove_response", %{ref: "stale"}) =~ "Request ready"

    upload = response_file(view, name, artifact)
    assert render_upload(upload, name) =~ name
    view |> form("#gateway-enrollment-import") |> render_submit()

    operation = progress[:operation_id]

    assert_receive {:gateway_enrollment_request, ^gateway, id,
                    {:import_enrollment_result, %{operation_id: ^operation, artifact: ^artifact}}}

    refute has_element?(view, "#gateway-enrollment-progress p", "Enrolled")
    reply_outcome(gateway, id, {:error, %EnrollmentError{code: :INVALID_BINDING}})
    assert render_async(view) =~ "Gateway could not verify the Portal binding."
    assert has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")

    upload = response_file(view, name, artifact)
    assert render_upload(upload, name) =~ name
    view |> form("#gateway-enrollment-import") |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id,
                    {:import_enrollment_result, %{operation_id: ^operation, artifact: ^artifact}}}

    reply(gateway, id, :ENROLLED, progress)
    assert render_async(view) =~ "Enrolled"
    refute has_element?(view, "#gateway-enrollment-import")
  end

  @tag :manual
  test "rejects invalid response file selections and incomplete uploads without forwarding",
       %{conn: conn, gateway: gateway} do
    {view, progress} = open_manual_attempt(conn, gateway)

    for {name, bytes, error} <- [
          {"response.txt", "header.binding.signature", "ending in .zaq"},
          {"empty.zaq", "", "response file is empty"},
          {"large.zaq", String.duplicate("x", 16_385), "exceeds the 16 KiB limit"}
        ] do
      upload = response_file(view, name, bytes)
      assert {:error, _} = render_upload(upload, name)
      assert render(view) =~ error
      assert has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")
      view |> element("button[aria-label='Remove #{name}']") |> render_click()
    end

    upload = response_file(view, "partial.zaq", "header.binding.signature")
    assert render_upload(upload, "partial.zaq", 50) =~ "partial.zaq"

    assert render_submit(view, "import_response", %{operation_id: progress[:operation_id]}) =~
             "The upload did not finish"

    refute_received {:gateway_enrollment_request, ^gateway, _, {:import_enrollment_result, _}}
  end

  @tag :manual
  test "an upload at the file limit reports an oversized signature without forwarding",
       %{conn: conn, gateway: gateway} do
    {view, progress} = open_manual_attempt(conn, gateway)
    artifact = String.duplicate("a", 16_380) <> ".a.a"
    upload = response_file(view, "oversized.zaq", artifact)

    assert render_upload(upload, "oversized.zaq") =~ "oversized.zaq"
    render_submit(view, "import_response", %{operation_id: progress[:operation_id]})

    assert render_async(view) =~ "Signed response exceeds the 12 KiB protocol limit."
    refute_received {:gateway_enrollment_request, ^gateway, _, {:import_enrollment_result, _}}
  end

  @tag :manual
  test "rejects multiple response files even if both have the correct extension",
       %{conn: conn, gateway: gateway} do
    {view, _progress} = open_manual_attempt(conn, gateway)

    upload =
      file_input(view, "#gateway-enrollment-import", :enrollment_response, [
        %{name: "one.zaq", content: "header.one.signature", type: "application/octet-stream"},
        %{name: "two.zaq", content: "header.two.signature", type: "application/octet-stream"}
      ])

    assert {:error, _} = render_upload(upload, "one.zaq")
    assert has_element?(view, "#gateway-enrollment-import .zaq-field-error", "Choose one")
    assert has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")
    refute_received {:gateway_enrollment_request, ^gateway, _, {:import_enrollment_result, _}}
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

  @tag :manual
  test "a rejected Automatic attempt accepts guarded corrected details with the same identity",
       context do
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
      mode: :AUTOMATIC,
      failure: %EnrollmentError{code: :PORTAL_AUTHENTICATION}
    )

    assert render_async(view) =~ @fingerprint
    assert has_element?(view, "dd", "Automatic")
    refute has_element?(view, "input[name=mode]")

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
    |> form("#gateway-enrollment-start")
    |> render_submit(%{
      "mode" => "manual",
      "installation_id" => previous_installation,
      "token" => fresh_token
    })

    refute_received {:gateway_enrollment_request, ^gateway, _, {:begin_manual, _}}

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
    assert request.expected_previous_operation_id == previous_operation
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

  defp open_manual_attempt(conn, gateway) do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}

    progress = [
      operation_id: Ecto.UUID.generate(),
      installation_id: Ecto.UUID.generate(),
      mode: :MANUAL,
      identity: identity()
    ]

    reply(gateway, id, :MANUAL_REQUEST_READY, progress)
    assert render_async(view) =~ "Request ready"
    {view, progress}
  end

  defp response_file(view, name, bytes) do
    file_input(view, "#gateway-enrollment-import", :enrollment_response, [
      %{name: name, content: bytes, type: "application/octet-stream"}
    ])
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
