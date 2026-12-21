defmodule ZaqWeb.GatewayEnrollmentFileControllerTest do
  use ZaqWeb.ConnCase, async: false
  use GenServer

  import Zaq.AccountsFixtures

  alias Zaq.Engine.Extension
  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{DownloadManualRequest, EnrollmentRequest}

  def start_link(state), do: GenServer.start_link(__MODULE__, state, [])

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call(
        {:enrollment, _deadline,
         %EnrollmentRequest{
           operation:
             {:download_manual_request, %DownloadManualRequest{operation_id: operation_id}}
         }},
        _from,
        %{owner: owner, reply: reply} = state
      ) do
    send(owner, {:enrollment_download, self(), operation_id})
    {:reply, reply, state}
  end

  test "denies a regular administrator before requesting the enrollment file", %{conn: conn} do
    user = admin_fixture(%{must_change_password: false})
    runtime = fake_runtime({:ok, <<1, 2, 3>>})

    conn =
      conn
      |> init_test_session(%{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
      |> get("/bo/gateway-enrollment/#{Ecto.UUID.generate()}/request")

    assert response(conn, 403) == "Access denied"
    refute_received {:enrollment_download, ^runtime, _operation_id}
    assert_private_no_store(conn)
  end

  test "maps an invalid operation ID to not found without a runtime request", %{conn: conn} do
    user = super_admin_fixture(%{must_change_password: false})
    runtime = fake_runtime({:ok, <<1, 2, 3>>})

    conn =
      conn
      |> init_test_session(%{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
      |> get("/bo/gateway-enrollment/not-a-uuid/request")

    assert response(conn, 404) == "Enrollment request unavailable"
    refute_received {:enrollment_download, ^runtime, _operation_id}
    assert_private_no_store(conn)
  end

  test "maps an unsupported enrollment download to not found", %{conn: conn} do
    user = super_admin_fixture(%{must_change_password: false})
    operation_id = Ecto.UUID.generate()
    runtime = fake_runtime({:error, :unsupported})

    conn =
      conn
      |> init_test_session(%{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
      |> get("/bo/gateway-enrollment/#{operation_id}/request")

    assert_receive {:enrollment_download, ^runtime, ^operation_id}
    assert response(conn, 404) == "Enrollment request unavailable"
    assert_private_no_store(conn)
  end

  test "maps a missing Gateway enrollment request to not found", %{conn: conn} do
    user = super_admin_fixture(%{must_change_password: false})
    operation_id = Ecto.UUID.generate()

    runtime =
      fake_runtime({:error, %{code: :NOT_FOUND, retry_after_seconds: 0}})

    conn =
      conn
      |> init_test_session(%{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
      |> get("/bo/gateway-enrollment/#{operation_id}/request")

    assert_receive {:enrollment_download, ^runtime, ^operation_id}
    assert response(conn, 404) == "Enrollment request unavailable"
    assert_private_no_store(conn)
  end

  test "returns unavailable when the extension runtime is not configured", %{conn: conn} do
    user = super_admin_fixture(%{must_change_password: false})
    operation_id = Ecto.UUID.generate()
    runtime = start_supervised!({Extension, name: nil, settings: []})
    put_config(:extension_runtime, runtime)

    conn =
      conn
      |> init_test_session(%{user_id: user.id, bo_session_nonce: user.bo_session_nonce})
      |> get("/bo/gateway-enrollment/#{operation_id}/request")

    assert response(conn, 503) == "Check enrollment status and retry the download"
    assert_private_no_store(conn)
  end

  defp fake_runtime(reply) do
    runtime =
      start_supervised!(%{
        id: make_ref(),
        start: {__MODULE__, :start_link, [%{owner: self(), reply: reply}]}
      })

    put_config(:extension_runtime, runtime)
    runtime
  end

  defp put_config(key, value) do
    previous = Application.fetch_env(:zaq, key)
    Application.put_env(:zaq, key, value)

    on_exit(fn ->
      case previous do
        {:ok, previous_value} -> Application.put_env(:zaq, key, previous_value)
        :error -> Application.delete_env(:zaq, key)
      end
    end)
  end

  defp assert_private_no_store(conn) do
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "content-disposition") == []
  end
end
