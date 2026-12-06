defmodule Zaq.UserPortal.ClientTest do
  use ExUnit.Case, async: false

  alias Zaq.UserPortal.Client

  @valid_metadata %{
    "status" => "ok",
    "message" => %{
      "message" => "Free credits activated — your ZAQ portal account is ready.",
      "offer_slug" => "free",
      "metadata" => %{
        "title" => "Activate your free credits",
        "body" => "To create your ZAQ account...",
        "accept_label" => "Accept & activate free credits",
        "decline_label" => "Decline — continue without free credits",
        "subtitle" => "Optional · You can skip this",
        "footnote" => "Free credits can be claimed later from the dashboard.",
        "banner_text" => "Claim your $2 in free AI credits — activate your ZAQ portal account."
      }
    }
  }

  setup do
    # This test exercises the real HTTP client, so it configures Req.Test plumbing
    # itself (the global test config mocks the client via Mox instead).
    Application.put_env(:zaq, Zaq.UserPortal.Client,
      req_options: [plug: {Req.Test, Zaq.UserPortal.Client}]
    )

    Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
      case conn.request_path do
        "/health/liveliness" ->
          Req.Test.json(conn, "I'm alive!")

        "/onboarding/free" ->
          Req.Test.json(conn, @valid_metadata)

        "/onboarding" ->
          Req.Test.json(conn, %{
            "status" => "ok",
            "user" => %{
              "id" => 1,
              "email" => "admin@example.com",
              "plan" => "free",
              "litellm_user_id" => "llm-user-test",
              "litellm_api_key" => "sk-test-key"
            }
          })

        "/account/email" ->
          Req.Test.json(conn, %{"ok" => true})
      end
    end)

    previous_lang = System.get_env("LANG")
    previous_lc_all = System.get_env("LC_ALL")
    previous_lc_messages = System.get_env("LC_MESSAGES")

    on_exit(fn ->
      restore_env("LANG", previous_lang)
      restore_env("LC_ALL", previous_lc_all)
      restore_env("LC_MESSAGES", previous_lc_messages)
    end)

    :ok
  end

  test "connect exchanges the token without sending email, plan or password" do
    Req.Test.expect(Client, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/connect"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer one-use"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      assert %{"machine_signals" => %{}, "network" => %{}} = params = Jason.decode!(body)

      assert Enum.sort(Map.keys(params)) == ~w(machine_signals network)

      Req.Test.json(conn, %{
        user: %{email: "admin@example.com", litellm_api_key: "router-key"},
        confirmation_token: "ack",
        installation_url: "https://instance.example.com",
        deploy_on_own_cluster: true
      })
    end)

    assert {:ok,
            %{
              email: "admin@example.com",
              litellm_api_key: "router-key",
              confirmation_token: "ack",
              installation_url: "https://instance.example.com",
              deploy_on_own_cluster: true
            }} = Client.connect("one-use")
  end

  test "connect returns the portal status without exposing its rejection body" do
    Req.Test.expect(Client, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/connect"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer one-use"]

      conn
      |> Plug.Conn.put_status(401)
      |> Req.Test.json(%{error: "invalid_token", detail: "portal-only detail"})
    end)

    assert Client.connect("one-use") == {:error, {:portal_status, 401}}
    Req.Test.verify!(Client)
  end

  test "Connect opt-in asks for a binding bearer without sending a fingerprint" do
    Req.Test.expect(Client, fn conn ->
      assert conn.request_path == "/connect"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer one-use"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert %{"request_bind_token" => true} = params = Jason.decode!(body)
      assert Enum.sort(Map.keys(params)) == ~w(machine_signals network request_bind_token)
      Req.Test.json(conn, connect_response("binding-bearer"))
    end)

    assert {:ok, %{bind_token: "binding-bearer"}} = Client.connect("one-use", true)
  end

  test "Connect accepts setup details but ignores an unsolicited or malformed bind bearer" do
    Req.Test.expect(Client, fn conn -> Req.Test.json(conn, connect_response("binding-bearer")) end)

    Req.Test.expect(Client, fn conn ->
      Req.Test.json(conn, connect_response("invalid header\r\n"))
    end)

    assert {:ok, unsolicited} = Client.connect("one-use")
    assert {:ok, malformed} = Client.connect("one-use", true)
    refute Map.has_key?(unsolicited, :bind_token)
    refute Map.has_key?(malformed, :bind_token)
  end

  test "bind sends the fingerprint with the separate bearer and returns Gateway setup credentials" do
    id = Ecto.UUID.generate()
    fingerprint = String.duplicate("ab", 48)
    token = String.duplicate("A", 43)

    Req.Test.expect(Client, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/bind"
      assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer binding-bearer"]
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(body) == %{"fingerprint" => fingerprint}

      Req.Test.json(conn, %{
        installation_id: id,
        enrollment_token: token,
        mode: "automatic",
        expires_at: DateTime.utc_now() |> DateTime.add(900, :second) |> DateTime.to_iso8601()
      })
    end)

    assert {:ok, %{installation_id: ^id, token: ^token}} =
             Client.bind("binding-bearer", fingerprint)
  end

  test "bind does not follow a redirect or expose its response body" do
    Req.Test.expect(Client, fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "https://other.example.test/bind")
      |> Plug.Conn.put_status(307)
      |> Req.Test.json(%{detail: "Portal-only detail"})
    end)

    assert {:error, {:portal_status, 307}} =
             Client.bind("binding-bearer", String.duplicate("ab", 48))
  end

  defp connect_response(bind_token) do
    %{
      user: %{email: "admin@example.com", litellm_api_key: "router-key"},
      confirmation_token: "ack",
      installation_url: "https://instance.example.com",
      deploy_on_own_cluster: true,
      bind_token: bind_token
    }
  end

  test "connect normalizes a transport failure" do
    Req.Test.expect(Client, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/connect"
      Req.Test.transport_error(conn, :econnrefused)
    end)

    assert Client.connect("one-use") == {:error, :portal_unavailable}
    Req.Test.verify!(Client)
  end

  test "connect rejects a success response with an invalid field type" do
    Req.Test.expect(Client, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/connect"

      Req.Test.json(conn, %{
        user: %{email: "admin@example.com", litellm_api_key: "router-key"},
        confirmation_token: "ack",
        installation_url: "https://instance.example.com",
        deploy_on_own_cluster: "true"
      })
    end)

    assert Client.connect("one-use") == {:error, :invalid_portal_response}
    Req.Test.verify!(Client)
  end

  test "confirmation posts only its token" do
    Req.Test.expect(Client, fn conn ->
      assert conn.method == "POST"
      assert conn.request_path == "/connect"
      assert Plug.Conn.get_req_header(conn, "authorization") == []
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert Jason.decode!(body) == %{"confirmation_token" => "ack"}
      Req.Test.json(conn, %{status: "connected"})
    end)

    assert :ok = Client.confirm_connection("ack")
  end

  test "confirmation rejects a 200 without the connected status" do
    Req.Test.expect(Client, fn conn -> Req.Test.json(conn, %{status: "pending"}) end)

    assert {:error, :invalid_portal_response} = Client.confirm_connection("ack")
  end

  test "confirmation rejects a success status other than 200" do
    Req.Test.expect(Client, fn conn -> Plug.Conn.send_resp(conn, 204, "") end)

    assert {:error, {:portal_status, 204}} = Client.confirm_connection("ack")
  end

  test "confirmation reports transport failure without returning request details" do
    Req.Test.stub(Client, fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

    assert {:error, :portal_unavailable} = Client.confirm_connection("ack")
  end

  # -- fetch_onboarding/1 --

  describe "fetch_onboarding/1" do
    test "returns {:ok, metadata} when portal is reachable and metadata is valid" do
      assert {:ok, body} = Client.fetch_onboarding("free")
      assert body["message"] == "Free credits activated — your ZAQ portal account is ready."
      assert body["metadata"]["title"] == "Activate your free credits"
      assert body["offer_slug"] == "free"
    end

    test "returns :unavailable when metadata endpoint returns 503" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(503)
        |> Req.Test.json(%{"error" => "service_unavailable"})
      end)

      assert Client.fetch_onboarding("free") == :unavailable
    end

    test "returns :unavailable when metadata endpoint has a transport error" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      assert Client.fetch_onboarding("free") == :unavailable
    end

    test "makes exactly one request when the portal is unreachable (no retries)" do
      test_pid = self()

      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        send(test_pid, {:portal_request, conn.request_path})
        Req.Test.transport_error(conn, :econnrefused)
      end)

      assert Client.fetch_onboarding("free") == :unavailable

      # Req's default `:safe_transient` retry would fire this 4 times for a GET;
      # `retry: false` guarantees a single attempt.
      assert_received {:portal_request, "/onboarding/free"}
      refute_received {:portal_request, _}
    end

    test "returns :unavailable when metadata endpoint returns 404" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        case conn.request_path do
          "/health/liveliness" ->
            Req.Test.json(conn, "I'm alive!")

          "/onboarding/free" ->
            conn
            |> Plug.Conn.put_status(404)
            |> Req.Test.json("Not Found")
        end
      end)

      assert Client.fetch_onboarding("free") == :unavailable
    end

    test "returns :unavailable when metadata body shape is unexpected" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        case conn.request_path do
          "/health/liveliness" -> Req.Test.json(conn, "I'm alive!")
          "/onboarding/free" -> Req.Test.json(conn, %{"unexpected" => "shape"})
        end
      end)

      assert Client.fetch_onboarding("free") == :unavailable
    end

    test "returns :unavailable when metadata has a transport error" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        case conn.request_path do
          "/health/liveliness" -> Req.Test.json(conn, "I'm alive!")
          "/onboarding/free" -> Req.Test.transport_error(conn, :econnrefused)
        end
      end)

      assert Client.fetch_onboarding("free") == :unavailable
    end
  end

  # -- onboard_user/1 --

  describe "onboard_user/1" do
    test "returns litellm_api_key on success" do
      assert {:ok, %{litellm_api_key: "sk-test-key"}} = Client.onboard_user("admin@example.com")
    end

    test "sends network block and machine_signals in request body" do
      test_pid = self()

      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request_body, Jason.decode!(body)})

        Req.Test.json(conn, %{
          "status" => "ok",
          "user" => %{"litellm_api_key" => "sk-test-key"}
        })
      end)

      assert {:ok, _} = Client.onboard_user("admin@example.com")

      assert_received {:request_body, body}
      assert %{"network" => network} = body
      assert is_binary(network["user_agent"])
      assert String.starts_with?(network["user_agent"], "ZaqApp/")
      # accept_lang and timezone_offset_minutes may be nil depending on the environment
      assert Map.has_key?(network, "accept_lang")
      assert Map.has_key?(network, "timezone_offset_minutes")
      # IP fields are not sent by the client — enriched portal-side
      refute Map.has_key?(network, "ip")
      refute Map.has_key?(network, "ip_country")
      refute Map.has_key?(network, "is_vpn")
      refute Map.has_key?(network, "is_tor")
      assert Map.has_key?(body, "machine_signals")
      assert body["machine_signals"]["version"] == 1
    end

    test "returns error on 400 response" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => "invalid_payload"})
      end)

      assert {:error, {400, %{"error" => "invalid_payload"}}} =
               Client.onboard_user("bad@example.com")
    end

    test "returns error on 500 response" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(500)
        |> Req.Test.json(%{"error" => "delivery_failed"})
      end)

      assert {:error, {500, _}} = Client.onboard_user("admin@example.com")
    end

    test "returns error on transport error" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               Client.onboard_user("admin@example.com")
    end

    test "sends nil locale when no locale environment variable is set" do
      System.delete_env("LANG")
      System.delete_env("LC_ALL")
      System.delete_env("LC_MESSAGES")

      test_pid = self()

      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:request_body, Jason.decode!(body)})

        Req.Test.json(conn, %{
          "status" => "ok",
          "user" => %{"litellm_api_key" => "sk-test-key"}
        })
      end)

      assert {:ok, _} = Client.onboard_user("admin@example.com")
      assert_received {:request_body, %{"network" => %{"accept_lang" => nil}}}
    end
  end

  # -- update_email/2 --

  describe "update_email/2" do
    test "returns :ok on 200" do
      assert :ok = Client.update_email("new@example.com", "sk-test-key")
    end

    test "sends PATCH to /account/email with litellm_api_key as Bearer token and email body" do
      test_pid = self()

      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        [auth] = Plug.Conn.get_req_header(conn, "authorization")
        send(test_pid, {:request, conn.method, conn.request_path, auth, Jason.decode!(body)})
        Req.Test.json(conn, %{"ok" => true})
      end)

      assert :ok = Client.update_email("new@example.com", "sk-my-key")

      assert_received {:request, "PATCH", "/account/email", "Bearer sk-my-key",
                       %{"email" => "new@example.com"}}
    end

    test "returns {:error, :portal_sync_failed} when api_key is nil" do
      assert {:error, :portal_sync_failed} = Client.update_email("user@example.com", nil)
    end

    test "returns {:error, :email_taken} on 409" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(409)
        |> Req.Test.json(%{"error" => "email_taken"})
      end)

      assert {:error, :email_taken} = Client.update_email("taken@example.com", "sk-test-key")
    end

    test "returns {:error, :same_email} on 422" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(422)
        |> Req.Test.json(%{"error" => "same_email"})
      end)

      assert {:error, :same_email} = Client.update_email("same@example.com", "sk-test-key")
    end

    test "returns {:error, :unauthorized} on 401" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(401)
        |> Req.Test.json(%{"error" => "unauthorized"})
      end)

      assert {:error, :unauthorized} = Client.update_email("user@example.com", "sk-test-key")
    end

    test "returns {:error, :invalid_email} on 400 invalid_email" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => "invalid_email"})
      end)

      assert {:error, :invalid_email} = Client.update_email("notanemail", "sk-test-key")
    end

    test "returns {:error, :invalid_payload} on other 400 responses" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(400)
        |> Req.Test.json(%{"error" => "invalid_payload"})
      end)

      assert {:error, :invalid_payload} = Client.update_email("bad@example.com", "sk-test-key")
    end

    test "returns {:error, :account_suspended} on 403" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(403)
        |> Req.Test.json(%{"error" => "account_suspended"})
      end)

      assert {:error, :account_suspended} =
               Client.update_email("user@example.com", "sk-test-key")
    end

    test "returns status and body for unknown portal errors" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        conn
        |> Plug.Conn.put_status(418)
        |> Req.Test.json(%{"error" => "teapot"})
      end)

      assert {:error, {418, %{"error" => "teapot"}}} =
               Client.update_email("user@example.com", "sk-test-key")
    end

    test "returns {:error, reason} on transport error" do
      Req.Test.stub(Zaq.UserPortal.Client, fn conn ->
        Req.Test.transport_error(conn, :econnrefused)
      end)

      assert {:error, _} = Client.update_email("user@example.com", "sk-test-key")
    end
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
