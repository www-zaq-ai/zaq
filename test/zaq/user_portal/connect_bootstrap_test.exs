defmodule Zaq.UserPortal.ConnectBootstrapTest do
  use Zaq.DataCase, async: false
  use Oban.Testing, repo: Zaq.Repo
  use ExUnitProperties

  import Mox
  alias StreamData
  alias Zaq.Accounts
  alias Zaq.Accounts.User
  alias Zaq.Engine.Extension.Health
  alias Zaq.Repo
  alias Zaq.System
  alias Zaq.UserPortal.{ClientMock, GatewayBinding, InstallationWorker, Onboarding}

  @fingerprint String.duplicate("ab", 48)
  @portal_url "https://portal.example.test"
  @setup_id "a01ea0e2-ddc4-420d-89de-1580396498d3"
  @enrollment_token String.duplicate("A", 43)

  defmodule GatewayRuntime do
    use GenServer

    def start_link(state), do: GenServer.start_link(__MODULE__, state)

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call(:snapshot, _from, state) do
      {:reply, %Health{status: state.health}, state}
    end

    def handle_call({:enrollment, _deadline, %{operation: {operation, request}}}, _from, state) do
      send(state.test, {:gateway_operation, operation, request})

      result =
        case Map.fetch(state.replies, operation) do
          {:ok, reply} when is_function(reply, 1) -> reply.(request)
          {:ok, reply} -> reply
          :error -> {:error, :unexpected_operation}
        end

      {:reply, result, state}
    end
  end

  setup :verify_on_exit!

  setup do
    Repo.delete_all(User)
    role = Repo.get_by!(Accounts.Role, name: "super_admin")
    admin = Repo.insert!(%User{username: "admin", role_id: role.id, password_hash: "bootstrap"})
    %{admin: admin}
  end

  test "rejects invalid registration without changing the bootstrap admin", %{admin: admin} do
    expect(ClientMock, :connect, fn "portal-token" -> {:ok, connection()} end)

    assert {:error, :registration_failed} =
             Onboarding.connect_bootstrap(admin, "portal-token", "weak")

    assert_admin_unchanged(admin)
    refute_enqueued(worker: InstallationWorker)
  end

  test "rejects installation URLs with query strings before registering", %{admin: admin} do
    expect(ClientMock, :connect, fn "portal-token" ->
      {:ok, connection(%{installation_url: "https://instance.example.com/path?query=value"})}
    end)

    assert {:error, :invalid_portal_response} =
             Onboarding.connect_bootstrap(admin, "portal-token", "StrongPass1!")

    assert_admin_unchanged(admin)
    refute_enqueued(worker: InstallationWorker)
  end

  test "does not connect when the caller is not the pending bootstrap admin", %{admin: admin} do
    other_user = %User{id: admin.id + 1}

    assert {:error, :bootstrap_unavailable} =
             Onboarding.connect_bootstrap(other_user, "portal-token", "StrongPass1!")

    assert_admin_unchanged(admin)
    refute_enqueued(worker: InstallationWorker)
  end

  test "does not connect when the bootstrap admin is no longer pristine", %{admin: admin} do
    Repo.update_all(from(user in User, where: user.id == ^admin.id),
      set: [must_change_password: false]
    )

    admin = Accounts.get_user!(admin.id)

    assert {:error, :bootstrap_unavailable} =
             Onboarding.connect_bootstrap(admin, "portal-token", "StrongPass1!")

    assert_admin_unchanged(admin)
    refute_enqueued(worker: InstallationWorker)
  end

  test "rolls registration back when Oban rejects the installation job", %{admin: admin} do
    Repo.query!(
      "ALTER TABLE oban_jobs ADD CONSTRAINT priority_range CHECK (worker <> 'Zaq.UserPortal.InstallationWorker' OR priority < 0) NOT VALID"
    )

    expect(ClientMock, :connect, fn "portal-token" -> {:ok, connection()} end)

    assert {:error, :installation_enqueue_failed} =
             Onboarding.connect_bootstrap(admin, "portal-token", "StrongPass1!")

    assert_admin_unchanged(admin)
    refute_enqueued(worker: InstallationWorker)
  end

  test "rolls registration back when local credential provisioning fails", %{admin: admin} do
    previous_config = Application.get_env(:zaq, Zaq.System.SecretConfig, [])
    Application.put_env(:zaq, Zaq.System.SecretConfig, encryption_key: nil, key_id: "v1")
    on_exit(fn -> Application.put_env(:zaq, Zaq.System.SecretConfig, previous_config) end)

    expect(ClientMock, :connect, fn "portal-token" -> {:ok, connection()} end)

    assert {:error, :local_setup_failed} =
             Onboarding.connect_bootstrap(admin, "portal-token", "StrongPass1!")

    assert_admin_unchanged(admin)
    assert is_nil(System.get_ai_provider_credential_by_name("ZAQ Router"))
    refute_enqueued(worker: InstallationWorker)
  end

  test "a healthy Gateway enrolls only after registration and confirmation", %{admin: admin} do
    gateway_runtime(:healthy, %{
      status: {:ok, %{phase: :UNPREPARED}},
      prepare: {:ok, prepared()},
      start: fn request ->
        {:ok,
         %{
           phase: :PENDING,
           mode: :AUTOMATIC,
           installation_id: request.installation_id,
           operation_id: request.operation_id
         }}
      end
    })

    expect(ClientMock, :connect, fn "portal-token", true ->
      assert Accounts.get_user!(admin.id).must_change_password
      refute_received {:gateway_operation, _, _}
      {:ok, connection(%{bind_token: "bind-token"})}
    end)

    expect(ClientMock, :confirm_connection, fn "ack-token" ->
      refute Accounts.get_user!(admin.id).must_change_password
      refute_received {:gateway_operation, _, _}
      :ok
    end)

    expect(ClientMock, :bind, fn "bind-token", @fingerprint ->
      assert_received {:gateway_operation, :status, _}
      assert_received {:gateway_operation, :prepare, _}
      {:ok, %{installation_id: @setup_id, token: @enrollment_token}}
    end)

    assert {:ok, %{id: admin_id}, _job_id, :ok} = finish_connect(admin)
    assert admin_id == admin.id

    assert_received {:gateway_operation, :start,
                     %{
                       installation_id: @setup_id,
                       token: @enrollment_token,
                       expected_previous_operation_id: nil
                     }}

    refute_received {:gateway_operation, _, _}

    assert_enqueued(
      worker: InstallationWorker,
      args: %{
        "installation_url" => "https://instance.example.com",
        "deploy_on_own_cluster" => false
      }
    )
  end

  test "a Gateway that is still checking does not request binding", %{admin: admin} do
    gateway_runtime(:checking)
    expect(ClientMock, :connect, fn "portal-token" -> {:ok, connection()} end)
    expect(ClientMock, :confirm_connection, fn "ack-token" -> :ok end)

    assert {:ok, _, _, :ok} = finish_connect(admin)
    refute_received {:gateway_operation, _, _}
  end

  test "an unconfirmed Connect does not use a returned bind token", %{admin: admin} do
    gateway_runtime(:healthy)
    expect_bind_token()
    expect(ClientMock, :confirm_connection, fn "ack-token" -> {:error, :portal_unavailable} end)

    assert {:ok, _, _, {:error, :portal_unavailable}} = finish_connect(admin)
    refute_received {:gateway_operation, _, _}
  end

  test "Connect does not replace an existing Manual enrollment", %{admin: admin} do
    gateway_runtime(:healthy, %{status: {:ok, %{phase: :MANUAL_REQUEST_READY, mode: :MANUAL}}})
    expect_bind_token()
    expect(ClientMock, :confirm_connection, fn "ack-token" -> :ok end)

    assert {:ok, _, _, :ok} = finish_connect(admin)
    assert_received {:gateway_operation, :status, _}
    refute_received {:gateway_operation, _, _}
  end

  test "Connect does not redeem a token when Gateway is configured for another Portal", %{
    admin: admin
  } do
    gateway_runtime(:healthy, %{status: {:ok, prepared("https://other.example.test")}})
    expect_bind_token()
    expect(ClientMock, :confirm_connection, fn "ack-token" -> :ok end)

    assert {:ok, _, _, {:ok, :gateway_enrollment_incomplete}} = finish_connect(admin)
    assert_received {:gateway_operation, :status, _}
    refute_received {:gateway_operation, _, _}
  end

  test "a lost Start acknowledgement leaves Connect complete without retrying", %{admin: admin} do
    gateway_runtime(:healthy, %{
      status: {:ok, prepared()},
      start: {:error, :outcome_unknown}
    })

    expect_bind_token()
    expect(ClientMock, :confirm_connection, fn "ack-token" -> :ok end)

    expect(ClientMock, :bind, fn "bind-token", @fingerprint ->
      {:ok, %{installation_id: @setup_id, token: @enrollment_token}}
    end)

    assert {:ok, %{must_change_password: false}, _, {:ok, :gateway_enrollment_incomplete}} =
             finish_connect(admin)

    assert_received {:gateway_operation, :status, _}
    assert_received {:gateway_operation, :start, _}
    refute_received {:gateway_operation, _, _}
  end

  test "a lost bind response leaves Connect complete and does not send Start", %{admin: admin} do
    gateway_runtime(:healthy, %{status: {:ok, prepared()}})
    expect_bind_token()
    expect(ClientMock, :confirm_connection, fn "ack-token" -> :ok end)

    expect(ClientMock, :bind, fn "bind-token", @fingerprint ->
      {:error, :portal_unavailable}
    end)

    assert {:ok, %{must_change_password: false}, _, {:ok, :gateway_enrollment_incomplete}} =
             finish_connect(admin)

    assert_received {:gateway_operation, :status, _}
    refute_received {:gateway_operation, _, _}
  end

  test "does not bind when a healthy Gateway Connect omits the bind token", %{admin: admin} do
    gateway_runtime(:healthy)

    stub(ClientMock, :bind, fn _bind_token, _fingerprint ->
      flunk("Portal bind should not be called without a bind token")
    end)

    expect(ClientMock, :connect, fn "portal-token", true -> {:ok, connection()} end)
    expect(ClientMock, :confirm_connection, fn "ack-token" -> :ok end)

    assert {:ok, %{must_change_password: false}, _, {:ok, :gateway_enrollment_incomplete}} =
             finish_connect(admin)

    refute_received {:gateway_operation, _, _}
  end

  test "does not bind when a prepared Gateway reports the Portal URL with the wrong scheme", %{
    admin: admin
  } do
    gateway_runtime(:healthy, %{status: {:ok, prepared("http://portal.example.test")}})

    stub(ClientMock, :bind, fn _bind_token, _fingerprint ->
      flunk("Portal bind should not be called for a non-HTTPS Portal URL")
    end)

    expect_bind_token()
    expect(ClientMock, :confirm_connection, fn "ack-token" -> :ok end)

    assert {:ok, %{must_change_password: false}, _, {:ok, :gateway_enrollment_incomplete}} =
             finish_connect(admin)

    assert_received {:gateway_operation, :status, _}
    refute_received {:gateway_operation, _, _}
  end

  test "does not bind when a prepared Gateway has no usable Portal URL", %{admin: admin} do
    gateway_runtime(:healthy, %{status: {:ok, prepared(nil)}})

    stub(ClientMock, :bind, fn _bind_token, _fingerprint ->
      flunk("Portal bind should not be called without a usable Portal URL")
    end)

    expect_bind_token()
    expect(ClientMock, :confirm_connection, fn "ack-token" -> :ok end)

    assert {:ok, %{must_change_password: false}, _, {:ok, :gateway_enrollment_incomplete}} =
             finish_connect(admin)

    assert_received {:gateway_operation, :status, _}
    refute_received {:gateway_operation, _, _}
  end

  property "does not enroll for nonbinary bind tokens", %{admin: admin} do
    gateway_runtime(:healthy, %{status: {:ok, prepared()}})

    stub(ClientMock, :bind, fn _bind_token, _fingerprint ->
      flunk("Portal bind should not be called for a nonbinary token")
    end)

    check all(
            token <-
              StreamData.one_of([
                StreamData.constant(nil),
                StreamData.boolean(),
                StreamData.integer(),
                StreamData.list_of(StreamData.integer(0..255), max_length: 12)
              ]),
            max_runs: 30
          ) do
      assert GatewayBinding.enroll(ClientMock, admin.id, token) == :incomplete
      refute_received {:gateway_operation, _, _}
    end
  end

  defp finish_connect(admin),
    do: Onboarding.connect_bootstrap(admin, "portal-token", "StrongPass1!")

  defp expect_bind_token do
    expect(ClientMock, :connect, fn "portal-token", true ->
      {:ok, connection(%{bind_token: "bind-token"})}
    end)
  end

  defp prepared(portal_url \\ @portal_url) do
    %{
      phase: :PREPARED,
      operation_id: nil,
      installation_id: nil,
      cleanup_pending: false,
      identity: %{fingerprint: @fingerprint},
      portal_url: portal_url
    }
  end

  defp gateway_runtime(health, replies \\ %{}) do
    runtime =
      start_supervised!({GatewayRuntime, %{test: self(), health: health, replies: replies}})

    put_config(:extension_runtime, runtime)
    put_config(:user_portal_base_url, @portal_url)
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

  defp assert_admin_unchanged(admin) do
    persisted_admin = Accounts.get_user!(admin.id)

    assert persisted_admin.email == admin.email
    assert persisted_admin.bo_session_nonce == admin.bo_session_nonce
    assert persisted_admin.portal_consent == admin.portal_consent
    assert persisted_admin.password_hash == admin.password_hash
    assert persisted_admin.must_change_password == admin.must_change_password
  end

  defp connection(overrides \\ %{}) do
    Map.merge(
      %{
        email: "admin@example.com",
        litellm_api_key: "router-key",
        confirmation_token: "ack-token",
        installation_url: "https://instance.example.com",
        deploy_on_own_cluster: false
      },
      overrides
    )
  end
end
