defmodule ZaqWeb.Live.BO.System.GatewayEnrollmentLiveTest do
  use ZaqWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Zaq.AccountsFixtures

  alias Phoenix.Channel.Server, as: ChannelServer
  alias Phoenix.LiveViewTest.UploadClient

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.ActionProtocol
  alias Zaq.Engine.Extension.Health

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

  alias Zaq.{Accounts, Event, ExtensionGateway, NodeRouter}
  alias ZaqWeb.Live.BO.System.GatewayEnrollmentLive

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

  @tag :manual
  test "response validation and unknown events preserve a selected Portal file",
       %{conn: conn, gateway: gateway} do
    {view, _progress} = open_manual_attempt(conn, gateway)
    name = "retained.zaq"
    upload = response_file(view, name, "header.binding.signature")
    assert render_upload(upload, name) =~ name

    assert render_change(view, "validate_response", %{}) =~ name
    assert has_element?(view, "#gateway-enrollment-import button[type=submit]:not([disabled])")
    assert render_click(view, "unknown_enrollment_event", %{}) =~ name
    assert has_element?(view, "#gateway-enrollment-import button[type=submit]:not([disabled])")
    refute_received {:gateway_enrollment_request, ^gateway, _, _}
  end

  test "a demoted administrator is redirected when confidential status authorization is rechecked",
       %{conn: conn, gateway: gateway} do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}
    reply(gateway, id, :UNPREPARED)
    assert render_async(view) =~ "Identity not prepared"

    admin = role_fixture(%{name: "admin"})
    assert {:ok, _user} = Accounts.update_user(user, %{role_id: admin.id})
    view |> element("#gateway-enrollment-status") |> render_click()
    assert_redirect(view, "/bo/system-config", 1_000)
    refute_received {:gateway_enrollment_request, ^gateway, _, _}
  end

  test "an exited enrollment task clears busy state while retaining prior progress" do
    prior_progress = %{phase: :UNPREPARED}

    socket = %Phoenix.LiveView.Socket{
      assigns: %{busy: :status, error: nil, progress: prior_progress, __changed__: %{}}
    }

    assert {:noreply, result} =
             GatewayEnrollmentLive.handle_async(
               :gateway_enrollment,
               {:exit, :test_worker_exit},
               socket
             )

    assert result.assigns.busy == nil
    assert result.assigns.progress == prior_progress

    assert result.assigns.error == %{
             message: "Status could not be read. Check status again.",
             correctable?: false
           }
  end

  @tag :manual
  test "empty and missing completed upload files are consumed with specific errors",
       %{conn: conn, gateway: gateway} do
    {view, progress} = open_manual_attempt(conn, gateway)
    name = "empty-after-upload.zaq"
    upload = response_file(view, name, "header.binding.signature")
    assert render_upload(upload, name) =~ name
    pid = upload |> UploadClient.channel_pids() |> Map.fetch!(name)
    path = ChannelServer.socket(pid).assigns.writer_state.path
    File.write!(path, "")

    assert render_submit(view, "import_response", %{operation_id: progress[:operation_id]}) =~
             "The response file is empty. Download it again in Portal."

    refute render(view) =~ name
    assert has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")
    refute_received {:gateway_enrollment_request, ^gateway, _, {:import_enrollment_result, _}}

    name = "missing-after-upload.zaq"
    upload = response_file(view, name, "header.binding.signature")
    assert render_upload(upload, name) =~ name
    pid = upload |> UploadClient.channel_pids() |> Map.fetch!(name)
    path = ChannelServer.socket(pid).assigns.writer_state.path
    File.rm!(path)

    assert render_submit(view, "import_response", %{operation_id: progress[:operation_id]}) =~
             "The upload did not finish. Choose the response file again and retry."

    refute render(view) =~ name
    assert has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")
    refute_received {:gateway_enrollment_request, ^gateway, _, {:import_enrollment_result, _}}
  end

  @tag :manual
  test "status retains an upload for the same attempt and cancels it for a replacement",
       %{conn: conn, gateway: gateway} do
    {view, progress} = open_manual_attempt(conn, gateway)
    name = "retained-on-refresh.zaq"
    upload = response_file(view, name, "header.binding.signature")
    assert render_upload(upload, name) =~ name

    view |> element("#gateway-enrollment-status") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}
    reply(gateway, id, :MANUAL_REQUEST_READY, progress)
    assert render_async(view) =~ name
    assert has_element?(view, "#gateway-enrollment-import button[type=submit]:not([disabled])")

    view |> element("#gateway-enrollment-status") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}

    reply(
      gateway,
      id,
      :MANUAL_REQUEST_READY,
      Keyword.put(progress, :operation_id, Ecto.UUID.generate())
    )

    assert render_async(view) =~ "Request ready"
    refute render(view) =~ name
    assert has_element?(view, "#gateway-enrollment-import")
    assert has_element?(view, "#gateway-enrollment-import button[type=submit][disabled]")
    refute_received {:gateway_enrollment_request, ^gateway, _, {:import_enrollment_result, _}}
  end

  test "rejected progress without a confirmed mode or attempt keeps retries unavailable",
       %{conn: conn, gateway: gateway} do
    {view, _progress} =
      mount_with_status(conn, gateway, :REJECTED,
        operation_id: Ecto.UUID.generate(),
        installation_id: Ecto.UUID.generate(),
        mode: :MODE_UNSPECIFIED,
        identity: identity()
      )

    safe_retry_message =
      "The original enrollment method or attempt could not be confirmed. " <>
        "Choose Check status before retrying."

    assert render(view) =~ safe_retry_message
    assert has_element?(view, "#gateway-enrollment-status")
    refute has_element?(view, "#gateway-enrollment-start")

    view |> element("#gateway-enrollment-status") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}

    reply(gateway, id, :REJECTED,
      mode: :AUTOMATIC,
      installation_id: Ecto.UUID.generate(),
      identity: identity()
    )

    assert render_async(view) =~ "Enrollment rejected"
    assert render(view) =~ safe_retry_message
    refute has_element?(view, "#gateway-enrollment-start")
    refute_received {:gateway_enrollment_request, ^gateway, _, {:start, _}}
  end

  @tag :manual
  test "automatic outcome-unknown import rejects malformed local and peer responses",
       %{conn: conn, gateway: gateway} do
    operation = Ecto.UUID.generate()

    {view, _progress} =
      mount_with_status(conn, gateway, :OUTCOME_UNKNOWN,
        mode: :AUTOMATIC,
        operation_id: operation,
        installation_id: Ecto.UUID.generate(),
        identity: identity()
      )

    assert has_element?(view, "#gateway-enrollment-import")
    assert has_element?(view, "#gateway-enrollment-resume")
    refute has_element?(view, "a[href*='request']")

    name = "bad.zaq"
    upload = response_file(view, name, "not-a-compact-response")
    assert render_upload(upload, name) =~ name
    view |> form("#gateway-enrollment-import") |> render_submit()

    assert render_async(view) =~
             "The Portal response file is invalid. Download it again in Portal."

    refute_received {:gateway_enrollment_request, ^gateway, _, {:import_enrollment_result, _}}

    artifact = "header.binding.signature"
    name = "good.zaq"
    upload = response_file(view, name, artifact)
    assert render_upload(upload, name) =~ name
    view |> form("#gateway-enrollment-import") |> render_submit()

    assert_receive {:gateway_enrollment_request, ^gateway, id,
                    {:import_enrollment_result, %{operation_id: ^operation, artifact: ^artifact}}}

    reply_outcome(gateway, id, {:error, %EnrollmentError{code: :INVALID_ARGUMENT}})

    assert render_async(view) =~
             "The Portal response file is invalid. Download it again in Portal."

    refute render(view) =~ "Check the installation ID and the one-time token format."
    refute_received {:gateway_enrollment_request, ^gateway, _, {:start, _}}
  end

  @tag :manual
  test "Manual start validates locally before forwarding corrected details",
       %{conn: conn, gateway: gateway} do
    {view, _progress} = mount_with_status(conn, gateway, :PREPARED, identity: identity())
    installation = Ecto.UUID.generate()
    initial_operation_id = form_operation_id(view)

    render_submit(view |> form("#gateway-enrollment-start"), %{
      "mode" => "manual",
      "installation_id" => installation,
      "token" => "bad"
    })

    assert render_async(view) =~ "Check the installation ID and the one-time token format."
    assert has_element?(view, "#gateway-enrollment-start")
    refute_received {:gateway_enrollment_request, ^gateway, _, {:begin_manual, _}}

    token = Base.url_encode64(:binary.copy(<<42>>, 32), padding: false)

    render_submit(view |> form("#gateway-enrollment-start"), %{
      "mode" => "manual",
      "installation_id" => installation,
      "token" => token
    })

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:begin_manual, request}}
    assert request.operation_id == initial_operation_id
    assert request.installation_id == installation
    assert request.token == token
    assert is_nil(request.expected_previous_operation_id)

    reply(gateway, id, :MANUAL_REQUEST_READY,
      operation_id: request.operation_id,
      installation_id: installation,
      mode: :MANUAL,
      identity: identity()
    )

    assert render_async(view) =~ "Request ready"
    refute render(view) =~ token
  end

  test "Automatic peer invalid-argument error keeps the same form identity correctable",
       %{conn: conn, gateway: gateway} do
    {view, _progress} = mount_with_status(conn, gateway, :PREPARED, identity: identity())
    installation = Ecto.UUID.generate()
    token = Base.url_encode64(:binary.copy(<<42>>, 32), padding: false)

    render_submit(view |> form("#gateway-enrollment-start"), %{
      "mode" => "automatic",
      "installation_id" => installation,
      "token" => token
    })

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:start, request}}
    reply_outcome(gateway, id, {:error, %EnrollmentError{code: :INVALID_ARGUMENT}})
    assert render_async(view) =~ "Check the installation ID and the one-time token format."
    assert has_element?(view, "#gateway-enrollment-start")
    assert has_element?(view, "#gateway-enrollment-status")
    refute render(view) =~ token
    assert form_operation_id(view) == request.operation_id
  end

  @tag :manual
  test "Manual peer invalid-argument error keeps the same form identity correctable",
       %{conn: conn, gateway: gateway} do
    {view, _progress} = mount_with_status(conn, gateway, :PREPARED, identity: identity())
    installation = Ecto.UUID.generate()
    token = Base.url_encode64(:binary.copy(<<42>>, 32), padding: false)

    render_submit(view |> form("#gateway-enrollment-start"), %{
      "mode" => "manual",
      "installation_id" => installation,
      "token" => token
    })

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:begin_manual, request}}
    reply_outcome(gateway, id, {:error, %EnrollmentError{code: :INVALID_ARGUMENT}})
    assert render_async(view) =~ "Check the installation ID and the one-time token format."
    assert has_element?(view, "#gateway-enrollment-start")
    assert has_element?(view, "#gateway-enrollment-status")
    refute render(view) =~ token
    assert has_element?(view, ~s(input[name="operation_id"][value="#{request.operation_id}"]))
  end

  test "resuming a binding write pending operation reports enrollment completion",
       %{conn: conn, gateway: gateway} do
    operation = Ecto.UUID.generate()

    {view, _progress} =
      mount_with_status(conn, gateway, :BINDING_WRITE_PENDING,
        mode: :AUTOMATIC,
        operation_id: operation,
        installation_id: Ecto.UUID.generate(),
        identity: identity()
      )

    assert has_element?(
             view,
             "#gateway-enrollment-progress",
             "Verified binding awaiting durable storage"
           )

    assert has_element?(view, "#gateway-enrollment-resume")
    refute has_element?(view, "#gateway-enrollment-start")

    view |> element("#gateway-enrollment-resume") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:resume, request}}
    assert request.operation_id == operation
    reply(gateway, id, :ENROLLED, operation_id: operation, identity: identity())
    assert render_async(view) =~ "Enrolled"
    refute has_element?(view, "#gateway-enrollment-resume")
  end

  test "status runtime failures expose outcome-unknown then unsupported messages", context do
    put_config(:extension_runtime, self())
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(context.conn, %{user_id: user.id})
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")
    assert_receive {:"$gen_call", health, :snapshot}
    GenServer.reply(health, %Health{status: :healthy})
    assert_receive {:"$gen_call", sidebar, :ui_catalog}
    GenServer.reply(sidebar, {:error, :unavailable})
    assert_receive {:"$gen_call", from, {:enrollment, _deadline, %{operation: {:status, _}}}}
    GenServer.reply(from, {:error, :outcome_unknown})
    assert render_async(view) =~ "Status could not be read. Check status again."
    assert has_element?(view, "#gateway-enrollment-status")

    view |> element("#gateway-enrollment-status") |> render_click()
    assert_receive {:"$gen_call", from, {:enrollment, _deadline, %{operation: {:status, _}}}}
    GenServer.reply(from, {:error, :unsupported})
    assert render_async(view) =~ "Gateway enrollment is not enabled on this connection."
    assert has_element?(view, "#gateway-enrollment-status")
  end

  test "an unspecified prepare reply asks the operator to check status",
       %{conn: conn, gateway: gateway} do
    {view, _progress} = mount_with_status(conn, gateway, :UNPREPARED)
    view |> element("#gateway-enrollment-prepare") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:prepare, _}}
    reply_outcome(gateway, id, {:error, %EnrollmentError{code: :CODE_UNSPECIFIED}})
    assert render_async(view) =~ "The result is unknown. Check status before trying again."
    assert render(view) =~ "Showing the last reported status."
    refute has_element?(view, "#gateway-enrollment-prepare")
    assert has_element?(view, "#gateway-enrollment-status")
    refute has_element?(view, "#gateway-enrollment-progress", "Status could not be read")
  end

  test "status wire errors render their mapped guidance and re-enable status",
       %{conn: conn, gateway: gateway} do
    {view, initial_id} = mount_view(conn, gateway)

    errors = [
      {:BUSY, 7, "Gateway is busy. Check status again shortly. Try again in 7 seconds."},
      {:CONFIGURATION, nil, "Check the Gateway and ZAQ Portal configuration."},
      {:CONFLICT, nil,
       "The installation or attempt no longer matches. Check status and confirm the installation in Portal."},
      {:NOT_FOUND, nil,
       "The installation or attempt no longer matches. Check status and confirm the installation in Portal."},
      {:PORTAL_CONFLICT, nil,
       "The installation or attempt no longer matches. Check status and confirm the installation in Portal."},
      {:PORTAL_REJECTED, nil, "Portal rejected the enrollment request."},
      {:PORTAL_TEMPORARY, nil, "Portal is temporarily unavailable."},
      {:RETRY_WINDOW_ELAPSED, nil,
       "The Portal retry window has elapsed. Confirm the installation state in Portal."}
    ]

    Enum.with_index(errors)
    |> Enum.each(fn {{code, delay, expected}, index} ->
      id =
        if index == 0 do
          initial_id
        else
          view |> element("#gateway-enrollment-status") |> render_click()
          assert_receive {:gateway_enrollment_request, ^gateway, request_id, {:status, _}}
          request_id
        end

      reply_outcome(
        gateway,
        id,
        {:error, %EnrollmentError{code: code, retry_after_seconds: delay}}
      )

      assert render_async(view) =~ expected
      assert has_element?(view, "#gateway-enrollment-status:not([disabled])")
    end)
  end

  test "Gateway Enrollment shows detailed connectivity", %{conn: conn, gateway: gateway} do
    {view, id} = mount_view(conn, gateway)
    reply(gateway, id, :UNPREPARED)
    render_async(view)

    assert has_element?(view, "#enrollment-extension-health", "Health RPC:")
    assert has_element?(view, "#enrollment-extension-health", "Last checked:")
    assert has_element?(view, "#enrollment-extension-health", "Response time:")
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
    assert has_element?(view, "#gateway-enrollment-progress", "Checking for enrollment updates")

    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}, 2_000
    reply(gateway, id, :OUTCOME_UNKNOWN, identity: identity(), operation_id: request.operation_id)
    assert render_async(view) =~ "Portal outcome unknown"

    assert has_element?(view, "#gateway-enrollment-resume[disabled]")
    view |> element("#gateway-enrollment-status") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}
    reply(gateway, id, :OUTCOME_UNKNOWN, identity: identity(), operation_id: request.operation_id)
    assert render_async(view) =~ "Portal outcome unknown"

    view |> element("#gateway-enrollment-resume") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:resume, resume}}
    assert resume.operation_id == request.operation_id

    reply(gateway, id, :OUTCOME_UNKNOWN,
      identity: identity(),
      operation_id: request.operation_id,
      failure: %EnrollmentError{code: :INVALID_BINDING}
    )

    assert render_async(view) =~ "Gateway could not verify the Portal binding"
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}, 2_000
    reply(gateway, id, :ENROLLED, identity: identity(), operation_id: request.operation_id)
    assert render_async(view) =~ "Enrolled"
    refute has_element?(view, "#gateway-enrollment-start")
    refute_receive {:gateway_enrollment_request, ^gateway, _, _}, 1_000
  end

  test "automatic status refresh stops after the retry budget and leaves manual status enabled",
       %{conn: conn, gateway: gateway} do
    operation = Ecto.UUID.generate()
    fields = [operation_id: operation, identity: identity()]
    {view, _progress} = mount_with_status(conn, gateway, :OUTCOME_UNKNOWN, fields)

    view |> element("#gateway-enrollment-resume") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:resume, _}}
    reply(gateway, id, :OUTCOME_UNKNOWN, fields)

    for _ <- 1..6 do
      assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}, 10_000
      reply(gateway, id, :OUTCOME_UNKNOWN, fields)
    end

    assert render_async(view) =~ "Select Check status to see the result."
    assert has_element?(view, "#gateway-enrollment-status:not([disabled])")
    refute_receive {:gateway_enrollment_request, ^gateway, _, _}, 1_000

    view |> element("#gateway-enrollment-status") |> render_click()
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}
    reply(gateway, id, :ENROLLED, fields)
    assert render_async(view) =~ "Enrolled"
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

  defp mount_view(conn, gateway) do
    user = super_admin_fixture(%{must_change_password: false})
    conn = init_test_session(conn, %{user_id: user.id})
    {:ok, view, _html} = live(conn, "/bo/gateway-enrollment")
    assert_receive {:gateway_enrollment_request, ^gateway, id, {:status, _}}
    {view, id}
  end

  defp mount_with_status(conn, gateway, phase, fields \\ []) do
    {view, id} = mount_view(conn, gateway)
    reply(gateway, id, phase, fields)
    assert render_async(view) =~ status_text(phase)
    progress = struct!(EnrollmentProgress, [{:phase, phase} | fields])
    {view, progress}
  end

  defp status_text(:UNPREPARED), do: "Identity not prepared"
  defp status_text(:PREPARED), do: "Ready for a Portal token"
  defp status_text(:REJECTED), do: "Enrollment rejected"
  defp status_text(:OUTCOME_UNKNOWN), do: "Portal outcome unknown"
  defp status_text(:BINDING_WRITE_PENDING), do: "Verified binding awaiting durable storage"

  defp form_operation_id(view) do
    html = render(view)

    [operation_id] =
      Regex.run(
        ~r/<input\b(?=[^>]*\bname="operation_id")(?=[^>]*\bvalue="([^"]+)")[^>]*>/,
        html,
        capture: :all_but_first
      )

    operation_id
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
