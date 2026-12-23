defmodule Zaq.Engine.Extension.ActionHttpTest do
  use Zaq.DataCase, async: false

  alias Zaq.Agent.Tools.{ActionContract, Registry}
  alias Zaq.Agent.Tools.General.HttpRequest
  alias Zaq.Engine.Connect
  alias Zaq.Engine.Extension

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionLimits,
    ActionReceipt,
    ActionRequest,
    ExecuteAction,
    GatewayEnvelope,
    GatewayHello,
    ListActions,
    TlsRotation
  }

  alias Zaq.ExtensionGateway
  alias Zaq.ExtensionGateway.Certificates
  alias Zaq.ExtensionGateway.ControlledHttp
  alias Zaq.System, as: SystemConfig

  alias Zaq.System.Actions.{
    ReadPublicConfig,
    ReadSetting,
    WritePublicConfig,
    WriteSetting
  }

  test "private settings are not Agent tools and parameters cannot grant Extension access" do
    refute Registry.valid_tool_key?("system.read_setting")
    refute Registry.valid_tool_key?("system.write_setting")
    prefix = "system.extension.gateway_state."
    row_key = prefix <> "identity"
    assert {:ok, _} = SystemConfig.set_config(row_key, "private")

    params = %{key: "identity", decrypt: false}
    write = %{key: "identity", value: "replacement", encrypted: false}

    assert {:ok, %{found: false}} =
             ActionContract.execute(ReadSetting, params, %{}, max_retries: 0)

    assert {:ok, %{}} = ActionContract.execute(WriteSetting, write, %{}, max_retries: 0)

    assert {:ok, %{found: true, value: "replacement"}} =
             ActionContract.execute(ReadSetting, params, %{}, max_retries: 0)

    assert {:ok, %{}} =
             ActionContract.execute(
               WriteSetting,
               Map.put(write, :settings_prefix, prefix),
               %{},
               max_retries: 0
             )

    assert SystemConfig.get_config(row_key) == "private"
  end

  test "public config uses the allowlist and returns the configured value unchanged" do
    value = "not a URL"
    old_url = Zaq.UserPortal.base_url()
    Application.put_env(:zaq, :user_portal_base_url, value)
    on_exit(fn -> Application.put_env(:zaq, :user_portal_base_url, old_url) end)

    assert {:ok, %{value: ^value}} =
             ActionContract.execute(
               ReadPublicConfig,
               %{key: "user_portal_base_url"},
               %{},
               max_retries: 0
             )

    assert {:ok, %{error: :unknown_config_key}} =
             ActionContract.execute(
               ReadPublicConfig,
               %{key: "encryption_key"},
               %{},
               max_retries: 0
             )
  end

  test "authenticated gateway Actions preserve private settings across a reconnect", %{
    gateway: gateway
  } do
    key = "installation_state"
    value = "opaque \0\"data\"\n"
    write = %{key: key, value: "", encrypted: false}
    read = %{key: key, decrypt: false}
    old_url = Zaq.UserPortal.base_url()
    Application.put_env(:zaq, :user_portal_base_url, "https://example.test/portal")
    on_exit(fn -> Application.put_env(:zaq, :user_portal_base_url, old_url) end)

    assert {:result_json, %{"value" => url}} =
             setting_action(gateway, "system.read_public_config", %{key: "user_portal_base_url"})

    assert url == Zaq.UserPortal.base_url()

    assert {:result_json, %{"error" => "unknown_config_key"}} =
             setting_action(gateway, "system.read_public_config", %{key: "encryption_key"})

    assert {:failure, %{code: :INVALID_ARGUMENT}} =
             setting_action(gateway, "system.read_setting", %{key: key})

    assert {:result_json, %{"found" => false}} =
             setting_action(gateway, "system.read_setting", read)

    assert {:failure, %{code: :INVALID_ARGUMENT}} =
             setting_action(gateway, "system.write_setting", Map.delete(write, :encrypted))

    assert setting_action(gateway, "system.write_setting", write) == {:result_json, %{}}

    assert setting_action(gateway, "system.read_setting", read) ==
             {:result_json, %{"found" => true, "value" => ""}}

    assert {:failure, %{code: :ACTION_FAILED}} =
             setting_action(gateway, "system.read_setting", %{read | decrypt: true})

    assert setting_action(gateway, "system.write_setting", %{
             write
             | encrypted: true,
               value: value
           }) ==
             {:result_json, %{}}

    assert {:result_json, %{"found" => true, "value" => stored}} =
             setting_action(gateway, "system.read_setting", read)

    refute stored =~ value
    assert SystemConfig.get_config("system.extension.gateway_state." <> key) == stored
    assert SystemConfig.get_config(key) == nil

    assert_receive {:gateway_connected, ^gateway, first}
    receipt(gateway, Ecto.UUID.generate(), 0)
    assert_receive {:gateway_rejection, ^gateway, %{code: :INVALID_ENVELOPE}}, 2_000
    assert_receive {:gateway_connected, ^gateway, second}, 2_000
    refute first == second
    assert_receive {:gateway_request, ^gateway, ^second, _}, 2_000

    assert setting_action(gateway, "system.read_setting", %{read | decrypt: true}) ==
             {:result_json, %{"found" => true, "value" => value}}
  end

  @tag max_envelope_bytes: 65_536
  test "maximum license records and an escaped head fit encrypted settings independently of enrollment",
       %{
         gateway: gateway
       } do
    prefix = "system.extension.gateway_state."
    key = "license_v1.artifact.fixture"
    head_key = "license_v1.head"
    enrollment = "portal_enrollment_v1"
    artifact = String.duplicate("a", 32_768)
    head = %{record: key, note: "opaque \"Gateway\" metadata", padding: ""}
    room = 60 * 1024 - byte_size(Jason.encode!(Jason.encode!(head)))
    head = Jason.encode!(%{head | padding: String.duplicate("x", room)})
    assert byte_size(Jason.encode!(head)) == 60 * 1024

    assert {:result_json, %{}} =
             setting_action(gateway, "system.write_setting", %{
               key: enrollment,
               value: "enrollment fixture",
               encrypted: true
             })

    for {license_key, value} <- [{key, artifact}, {head_key, head}] do
      assert {:result_json, %{}} =
               setting_action(gateway, "system.write_setting", %{
                 key: license_key,
                 value: value,
                 encrypted: true
               })

      stored = SystemConfig.get_config(prefix <> license_key)
      assert String.starts_with?(stored, "enc:")
      assert byte_size(stored) > byte_size(value)
      refute String.contains?(stored, value)

      assert {:result_json, %{"found" => true, "value" => ^value}} =
               setting_action(gateway, "system.read_setting", %{key: license_key, decrypt: true})
    end

    assert {:result_json, %{"found" => true, "value" => "enrollment fixture"}} =
             setting_action(gateway, "system.read_setting", %{key: enrollment, decrypt: true})
  end

  setup context do
    {:ok, _} = SystemConfig.set_config("outbound_http.enabled", true)
    {:ok, _} = SystemConfig.set_config("outbound_http.block_loopback", false)
    parent = self()
    server = start_supervised!({Bandit, plug: {ControlledHttp, parent}, port: 0})
    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    directory = Path.join(System.tmp_dir!(), "zah-#{System.unique_integer([:positive])}")
    settings = ExtensionGateway.certificates!(directory)
    envelope_limit = Map.get(context, :max_envelope_bytes, 262_144)

    limits = %ActionLimits{
      max_concurrent: Map.get(context, :max_concurrent, 2),
      max_unreceipted_replies: Map.get(context, :max_unreceipted_replies, 8),
      max_unreceipted_bytes: Map.get(context, :max_unreceipted_bytes, 1_048_576),
      max_timeout_ms: 5_000,
      max_json_depth: 32,
      max_reply_envelope_bytes: envelope_limit,
      receipt_timeout_ms: 5_000
    }

    capabilities = Map.get(context, :capabilities, ["health.v1", "actions.v1"])

    gateway =
      ExtensionGateway.start!(directory,
        notify: if(Map.get(context, :handover, false), do: {:handover, parent}, else: parent),
        hello:
          {:hello,
           %GatewayHello{
             selected_version: 1,
             capabilities: capabilities,
             max_envelope_bytes: envelope_limit,
             action_limits: if("actions.v1" in capabilities, do: limits)
           }}
      )

    action_supervisor = start_supervised!({Task.Supervisor, []})

    runtime =
      start_supervised!(
        {Extension,
         name: nil,
         settings: settings,
         reconnect_interval_ms: 20,
         action_supervisor: action_supervisor}
      )

    on_exit(fn ->
      if Map.get(context, :handover, false) and Process.alive?(runtime),
        do: GenServer.stop(runtime)

      ExtensionGateway.stop(gateway)
      File.rm_rf!(directory)
    end)

    assert_receive {:gateway_request, ^gateway, _, _}, 2_000
    Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")

    %{
      gateway: gateway,
      runtime: runtime,
      action_supervisor: action_supervisor,
      directory: directory,
      settings: settings,
      url: "http://127.0.0.1:#{port}/private"
    }
  end

  test "manages a scoped credential and injects, replaces and retires it through Channels",
       %{gateway: gateway, url: url} do
    schemes = %{key: "custom_authorization_schemes"}
    use_scheme = Map.put(schemes, :value, ["GatewayEnrollment"])

    assert {:result_json, %{"value" => []}} =
             config_action(gateway, "read_public_config", schemes)

    assert {:result_json, %{"value" => ["GatewayEnrollment"]}} =
             config_action(gateway, "write_public_config", use_scheme)

    refute Registry.valid_tool_key?("http.save_credential")
    refute Registry.valid_tool_key?("system.write_public_config")

    provider = %{
      name: "Enrollment provider",
      authorization_scheme: "gatewayenrollment",
      host_patterns: ["127.0.0.1"],
      enabled: true
    }

    assert {:result_json, %{"id" => provider_id}} =
             http_management(gateway, "save_provider", provider)

    assert {:ok, bo_provider} =
             SystemConfig.create_http_credential_provider(
               Map.merge(provider, %{
                 name: "BO only",
                 placement: "authorization",
                 auth_kind: "custom"
               })
             )

    assert {:result_json, %{"items" => [%{"id" => ^provider_id}]}} =
             http_management(gateway, "list_providers", %{})

    assert {:result_json, %{"error" => "not_found"}} =
             http_management(gateway, "save_provider", Map.put(provider, :id, bo_provider.id))

    token = "enc:looks-like-ciphertext"
    credential = %{provider_id: provider_id, name: "Enrollment credential", token: token}

    assert {:result_json, %{"error" => "not_found"}} =
             http_management(gateway, "save_credential", %{
               credential
               | provider_id: bo_provider.id
             })

    assert {:result_json, %{"id" => id, "name" => name, "provider_id" => ^provider_id}} =
             http_management(gateway, "save_credential", credential)

    assert {:error, :not_found} = Connect.fetch_credential(id)
    assert {:ok, %{api_key: ^token}} = Connect.fetch_credential(id, access_scopes: ["extension"])

    assert %{rows: [[ciphertext]]} =
             Zaq.Repo.query!("SELECT api_key FROM connect_credentials WHERE id = $1", [id])

    assert String.starts_with?(ciphertext, "enc:")
    refute ciphertext =~ token

    assert {:result_json,
            %{"items" => [%{"id" => ^id, "name" => ^name, "provider_id" => ^provider_id}]}} =
             http_management(gateway, "list_credentials", %{provider_id: provider_id})

    assert {:result_json, %{"error" => "provider_in_use"}} =
             http_management(gateway, "delete_provider", %{id: provider_id})

    assert_receive {:gateway_connected, ^gateway, first}
    receipt(gateway, Ecto.UUID.generate(), 0)
    assert_receive {:gateway_rejection, ^gateway, %{code: :INVALID_ENVELOPE}}, 2_000
    assert_receive {:gateway_connected, ^gateway, second}, 2_000
    refute first == second
    assert_receive {:gateway_request, ^gateway, ^second, _}, 2_000

    request = %{
      method: "GET",
      url: URI.to_string(%{URI.parse(url) | path: "/inspect-authorization"}),
      credential_id: id
    }

    assert {:error, _} = ActionContract.execute(HttpRequest, request, %{}, max_retries: 0)

    assert {:error, _} =
             ActionContract.execute(
               HttpRequest,
               Map.put(request, :credential_access, %{access_scopes: ["extension"]}),
               %{event_opts: [confidential: true]},
               max_retries: 0
             )

    refute_received {:http_authorization, _}

    assert {:result_json, %{"status" => 200}} =
             setting_action(gateway, "general.http_request", request)

    assert_receive {:http_authorization, ["GatewayEnrollment " <> ^token]}

    replacement = "replacement-token"
    update = credential |> Map.put(:id, id) |> Map.put(:token, replacement)
    assert {:result_json, %{"id" => ^id}} = http_management(gateway, "save_credential", update)

    assert {:result_json, %{"status" => 200}} =
             setting_action(gateway, "general.http_request", request)

    assert_receive {:http_authorization, ["GatewayEnrollment " <> ^replacement]}

    provider_update = Map.put(provider, :id, provider_id)

    for rejected <- [%{enabled: false}, %{host_patterns: ["elsewhere.example.com"]}] do
      assert {:result_json, %{"id" => ^provider_id}} =
               http_management(gateway, "save_provider", Map.merge(provider_update, rejected))

      assert {:failure, %{code: :ACTION_FAILED}} =
               setting_action(gateway, "general.http_request", request)

      refute_received {:http_authorization, _}
    end

    assert {:result_json, %{"id" => ^provider_id}} =
             http_management(gateway, "save_provider", provider_update)

    assert {:result_json, %{"value" => []}} =
             config_action(gateway, "write_public_config", Map.put(schemes, :value, []))

    assert {:failure, %{code: :ACTION_FAILED}} =
             setting_action(gateway, "general.http_request", request)

    refute_received {:http_authorization, _}

    assert {:ok, %{api_key: ^replacement}} =
             Connect.fetch_credential(id, access_scopes: ["extension"])

    assert {:result_json, %{"value" => ["GatewayEnrollment"]}} =
             config_action(gateway, "write_public_config", use_scheme)

    assert {:result_json, %{"deleted" => true}} =
             http_management(gateway, "delete_credential", %{provider_id: provider_id, id: id})

    assert {:failure, %{code: :ACTION_FAILED}} =
             setting_action(gateway, "general.http_request", request)

    refute_received {:http_authorization, _}

    assert {:result_json, %{"deleted" => true}} =
             http_management(gateway, "delete_provider", %{id: provider_id})
  end

  test "public config changes outbound HTTP enabled over the wire without widening policy", %{
    gateway: gateway
  } do
    key = "outbound_http_enabled"
    original = SystemConfig.get_outbound_http_policy()

    assert {:result_json, %{"value" => original.enabled}} ==
             config_action(gateway, "read_public_config", %{key: key})

    assert {:result_json, %{"value" => false}} =
             config_action(gateway, "write_public_config", %{key: key, value: false})

    assert SystemConfig.get_outbound_http_policy() == %{original | enabled: false}

    assert {:result_json, %{"error" => "read_only"}} =
             config_action(gateway, "write_public_config", %{
               key: "user_portal_base_url",
               value: "https://different.example.test"
             })

    assert {:failure, %{code: :INVALID_ARGUMENT}} =
             config_action(gateway, "write_public_config", %{
               key: key,
               value: true,
               extension: true
             })

    assert {:result_json, %{"value" => false}} =
             config_action(gateway, "read_public_config", %{key: key})
  end

  test "allows only the Extension to replace the outbound HTTP method list", %{gateway: gateway} do
    assert {:ok, _} = SystemConfig.set_config("outbound_http.allowed_methods", ~s(["GET","HEAD"]))

    assert {:ok, _} =
             SystemConfig.set_config("outbound_http.blacklisted_hosts", ~s(["blocked.test"]))

    original_policy = SystemConfig.get_outbound_http_policy()
    key = "outbound_http_allowed_methods"

    assert {:result_json, %{"value" => ["GET", "HEAD"]}} =
             config_action(gateway, "read_public_config", %{key: key})

    assert {:error, _} = Jido.Exec.run(WritePublicConfig, %{key: key, value: ["POST"]}, %{})
    refute Registry.valid_tool_key?("system.read_public_config")
    refute Registry.valid_tool_key?("system.write_public_config")

    for methods <- [[], ["TRACE"]] do
      assert {:result_json, %{"error" => "invalid_configuration"}} =
               config_action(gateway, "write_public_config", %{key: key, value: methods})
    end

    assert {:failure, %{code: :INVALID_ARGUMENT}} =
             config_action(gateway, "write_public_config", %{
               key: key,
               value: ["POST"],
               enabled: false
             })

    assert SystemConfig.get_outbound_http_policy() == original_policy

    assert {:result_json, %{"value" => ["GET", "POST"]}} =
             config_action(gateway, "write_public_config", %{
               key: key,
               value: ["get", " POST ", "GET"]
             })

    assert SystemConfig.get_outbound_http_policy() == %{
             original_policy
             | allowed_methods: ~w(GET POST)
           }

    assert {:result_json, %{"value" => ["GET", "POST"]}} =
             config_action(gateway, "read_public_config", %{key: key})
  end

  test "rejects invalid schemes and secret-bearing header input", %{gateway: gateway, url: url} do
    key = "custom_authorization_schemes"

    for schemes <- [
          ["GatewayEnrollment", "gatewayenrollment"],
          ["Bad\r\nScheme"],
          [""],
          ["Bearer"]
        ] do
      assert {:result_json, %{"error" => "invalid_configuration"}} =
               config_action(gateway, "write_public_config", %{key: key, value: schemes})
    end

    assert {:failure, %{code: :INVALID_ARGUMENT}} =
             http_management(gateway, "save_credential", %{
               provider_id: 1,
               name: "Enrollment credential",
               token: "secret\r\nInjected: secret"
             })

    assert {:failure, %{code: :INVALID_ARGUMENT}} =
             config_action(gateway, "write_public_config", %{
               key: key,
               value: ["GatewayEnrollment"],
               enabled: true
             })

    assert {:failure, %{code: :INVALID_ARGUMENT}} =
             http_management(gateway, "list_providers", %{gateway_managed: false})

    assert {:failure, %{code: :ACTION_FAILED}} =
             setting_action(gateway, "general.http_request", %{
               method: "GET",
               url: url,
               headers: %{"Authorization" => "literal-secret"}
             })
  end

  test "a policy-blocked POST returns a typed no-dispatch failure without sending HTTP", %{
    gateway: gateway,
    url: url
  } do
    assert {:ok, _} = SystemConfig.set_config("outbound_http.allowed_methods", ~s(["GET"]))
    proof = "private-portal-proof"

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        id =
          invoke(
            gateway,
            "general.http_request",
            %{method: "POST", url: url, body: %{proof: proof}, response_format: "raw"},
            :ASYNC
          )

        assert_receive {:gateway_action_reply, ^gateway, ^id,
                        %{sequence: relayed, outcome: {:relayed, _}}}

        receipt(gateway, id, relayed)

        assert_receive {:gateway_action_reply, ^gateway, ^id,
                        %{sequence: terminal, outcome: {:failure, failure}}}

        assert %{
                 code: :ACTION_FAILED,
                 effects_may_have_occurred: true,
                 safe_message: "",
                 http_not_dispatched_reason: :HTTP_METHOD_NOT_ALLOWED
               } = failure

        receipt(gateway, id, terminal)
        refute inspect(failure) =~ proof
      end)

    refute log =~ proof
    refute_receive {:http_waiting, _}
    refute_received {:node_router_event, %Zaq.Event{request: %{request: %Zaq.HttpRequest{}}}}
    refute_received {:node_router_event, %Zaq.Event{request: %Zaq.HttpRequest{}}}
  end

  test "a POST with an oversized reply retains an uncertain outcome after dispatch", %{
    gateway: gateway,
    url: url
  } do
    assert {:ok, ["POST"]} = SystemConfig.replace_http_allowed_methods(["POST"])
    assert {:ok, _} = SystemConfig.set_config("outbound_http.max_response_bytes", "1")

    id =
      invoke(
        gateway,
        "general.http_request",
        %{method: "POST", url: url, body: %{proof: "proof"}, response_format: "raw"},
        :SYNC
      )

    assert_receive {:http_waiting, http}, 2_000
    send(http, :release)

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: terminal, outcome: {:failure, failure}}}

    assert %{
             code: :ACTION_FAILED,
             effects_may_have_occurred: true,
             http_not_dispatched_reason: nil
           } = failure

    receipt(gateway, id, terminal)
    refute inspect(failure) =~ "response-marker"
  end

  @tag max_envelope_bytes: 98_304
  test "the existing HTTP Action relays maximum license file and control bytes without truncation",
       %{
         gateway: gateway,
         url: url
       } do
    assert {:ok, ["POST"]} = SystemConfig.replace_http_allowed_methods(["POST"])
    url = URI.to_string(%{URI.parse(url) | path: "/license-get-fixture"})
    control = String.duplicate("r", 16_384)

    id =
      invoke(
        gateway,
        "general.http_request",
        %{
          method: "POST",
          url: url,
          body: %{request: control},
          response_format: "raw"
        },
        :SYNC
      )

    assert_receive {:license_get_request, body}, 2_000
    assert Jason.decode!(body) == %{"request" => control}

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: sequence, outcome: {:result_json, json}}},
                   2_000

    receipt(gateway, id, sequence)
    assert byte_size(json) > 65_536
    assert byte_size(json) < 98_304

    assert %{"body_encoding" => "base64", "body" => encoded, "truncated" => false} =
             Jason.decode!(json)

    assert byte_size(encoded) == 65_576
    entity = Base.decode64!(encoded)
    assert byte_size(entity) == 49_181

    assert Jason.decode!(entity) == %{
             "artifact" => String.duplicate("a", 32_768),
             "response" => String.duplicate("c", 16_384)
           }
  end

  @tag capabilities: ["health.v1"]
  test "health-only peers reject Action requests and reconnect without dispatching HTTP",
       %{gateway: gateway, url: url} do
    # setup's gateway_request is the completed negotiation barrier.
    assert_receive {:gateway_connected, ^gateway, initial}, 2_000
    id = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :ASYNC)
    assert_receive {:gateway_rejection, ^gateway, %{code: :UNSUPPORTED_OPERATION}}, 2_000
    assert_receive {:gateway_connected, ^gateway, replacement}, 2_000
    refute replacement == initial
    assert_receive {:gateway_request, ^gateway, ^replacement, _}, 2_000
    refute_receive {:gateway_action_reply, ^gateway, ^id, _}, 100
    refute_receive {:http_waiting, _}, 100
  end

  test "a real Channels HTTP Action can wait while another invocation finishes without leaking either hop",
       context do
    %{gateway: gateway, url: url} = context

    http_id =
      invoke(
        gateway,
        "general.http_request",
        %{method: "GET", url: url, headers: %{"x-private" => "request-marker"}},
        :ASYNC
      )

    assert_receive {:gateway_action_reply, ^gateway, ^http_id,
                    %{sequence: 1, outcome: {:relayed, _}}},
                   2_000

    receipt(gateway, http_id, 1)
    assert_receive {:http_waiting, http}, 2_000
    math_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^math_id,
                    %{sequence: 2, outcome: {:result_json, json}}},
                   2_000

    assert Jason.decode!(json) == %{"result" => 5.0}
    receipt(gateway, math_id, 2)
    send(http, :release)

    assert_receive {:gateway_action_reply, ^gateway, ^http_id,
                    %{sequence: 3, outcome: {:result_json, json}}},
                   2_000

    assert Jason.decode!(json)["body"] == %{"private" => "response-marker"}
    receipt(gateway, http_id, 3)
    refute_receive {:node_router_event, %Zaq.Event{request: %{request: %Zaq.HttpRequest{}}}}
    refute_receive {:node_router_event, %Zaq.Event{request: %Zaq.HttpRequest{}}}
  end

  @tag max_concurrent: 1
  test "deadline expiry sends one outcome but retains execution capacity until the real HTTP worker exits",
       context do
    %{gateway: gateway, runtime: runtime, url: url} = context
    id = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :ASYNC, 500)

    assert_receive {:gateway_action_reply, ^gateway, ^id, %{sequence: 1, outcome: {:relayed, _}}},
                   2_000

    receipt(gateway, id, 1)
    assert_receive {:http_waiting, http}, 2_000

    worker =
      runtime
      |> :sys.get_state()
      |> Map.fetch!(:actions)
      |> Map.fetch!(:workers)
      |> Map.values()
      |> hd()

    monitor = Process.monitor(worker.pid)

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: 2, outcome: {:failure, failure}}},
                   2_000

    assert failure.code == :DEADLINE_EXCEEDED
    assert failure.effects_may_have_occurred
    receipt(gateway, id, 2)

    busy_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^busy_id,
                    %{sequence: 3, outcome: {:failure, %{code: :RESOURCE_EXHAUSTED}}}},
                   2_000

    receipt(gateway, busy_id, 3)
    send(http, :release)
    assert_receive {:DOWN, ^monitor, :process, _, _}, 2_000
    refute_receive {:gateway_action_reply, ^gateway, ^id, _}
    next_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^next_id,
                    %{sequence: 4, outcome: {:result_json, _}}},
                   2_000

    receipt(gateway, next_id, 4)
  end

  @tag capabilities: ["health.v1", "actions.v1", "actions.execution-timeout.v1"]
  test "opted-in timeout interrupts the Action runner while the HTTP peer is still working",
       %{gateway: gateway, url: url, action_supervisor: supervisor} do
    id = Ecto.UUID.generate()

    push_invocation(gateway, id, "general.http_request", %{method: "GET", url: url}, :ASYNC, 800,
      interrupt_on_timeout: true
    )

    assert_receive {:gateway_action_reply, ^gateway, ^id, %{sequence: 1, outcome: {:relayed, _}}}
    receipt(gateway, id, 1)
    assert_receive {:http_waiting, http}, 2_000
    on_exit(fn -> send(http, :release) end)
    [worker] = Task.Supervisor.children(supervisor)
    monitor = Process.monitor(worker)

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: 2, outcome: {:failure, failure}}},
                   2_000

    assert failure.code == :DEADLINE_EXCEEDED
    assert failure.effects_may_have_occurred
    receipt(gateway, id, 2)

    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 2_000
    assert Process.alive?(http)
    send(http, :release)
    refute_receive {:gateway_action_reply, ^gateway, ^id, _}
  end

  test "execution timeout without negotiation is rejected before Action dispatch",
       %{gateway: gateway, url: url, action_supervisor: supervisor} do
    id = Ecto.UUID.generate()

    push_invocation(gateway, id, "general.http_request", %{method: "GET", url: url}, :ASYNC, 800,
      interrupt_on_timeout: true
    )

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: 1, outcome: {:failure, failure}}},
                   2_000

    assert failure.code == :INVALID_ARGUMENT
    refute failure.effects_may_have_occurred
    receipt(gateway, id, 1)
    assert Task.Supervisor.children(supervisor) == []
    refute_received {:http_waiting, _}
  end

  @tag handover: true, max_concurrent: 2, max_unreceipted_replies: 2
  test "routes a lost Action worker to the draining stream and discards old work on close",
       %{
         gateway: gateway,
         runtime: runtime,
         action_supervisor: action_supervisor,
         directory: directory,
         settings: settings,
         url: url
       } do
    %{handler: old_handler, managed: old_managed} = await_handover_hello(gateway)
    old_monitor = Process.monitor(old_handler)

    next_directory = Path.join(directory, "b")
    next_settings = ExtensionGateway.certificates!(next_directory)

    next =
      ExtensionGateway.start!(next_directory,
        notify: {:handover, self()},
        response: :manual,
        hello:
          {:hello,
           %GatewayHello{
             selected_version: 1,
             capabilities: ["health.v1", "actions.v1"],
             max_envelope_bytes: 262_144,
             action_limits: %ActionLimits{
               max_concurrent: 2,
               max_unreceipted_replies: 2,
               max_unreceipted_bytes: 1_048_576,
               max_timeout_ms: 5_000,
               max_json_depth: 32,
               max_reply_envelope_bytes: 262_144,
               receipt_timeout_ms: 15_000
             }
           }}
      )

    on_exit(fn ->
      ExtensionGateway.stop(next)
      File.rm_rf!(next_directory)
    end)

    next_generation = manifest_generation(next_settings)
    Certificates.publish!(settings, next_settings)

    before_a = MapSet.new(Task.Supervisor.children(action_supervisor))
    action_a = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :SYNC)
    assert_receive {:http_waiting, http_a}, 2_000
    on_exit(fn -> send(http_a, :release) end)
    [worker_a] = Task.Supervisor.children(action_supervisor) -- MapSet.to_list(before_a)
    worker_a_monitor = Process.monitor(worker_a)

    before_b = MapSet.new(Task.Supervisor.children(action_supervisor))
    action_b = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :SYNC)
    assert_receive {:http_waiting, http_b}, 2_000
    on_exit(fn -> send(http_b, :release) end)
    [worker_b] = Task.Supervisor.children(action_supervisor) -- MapSet.to_list(before_b)
    worker_b_monitor = Process.monitor(worker_b)
    assert Process.alive?(worker_b)

    rotation_id = Ecto.UUID.generate()

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: rotation_id,
      protocol_version: 1,
      payload: {:tls_rotation, %TlsRotation{credential_generation: next_generation}}
    })

    candidate = await_handover_hello(next)
    candidate_handler = candidate.handler
    assert rotation_id != ""
    assert candidate.offer.replacement.predecessor_stream_id == old_managed.stream_id
    assert candidate.offer.replacement.credential_generation == next_generation

    pair = %Zaq.Engine.Extension.Rpc.Gateway.V1.HandoverPair{
      predecessor_stream_id: old_managed.stream_id,
      successor_stream_id: candidate.managed.stream_id,
      credential_generation: next_generation
    }

    assert_receive {:gateway_probe, ^next, ^candidate_handler, probe_id, _received_at, true},
                   3_000

    ExtensionGateway.push(next, %GatewayEnvelope{
      request_id: probe_id,
      protocol_version: 1,
      payload:
        {:health_response, %Zaq.Engine.Extension.Rpc.Gateway.V1.HealthResponse{status: "ok"}}
    })

    assert_control(gateway, old_handler, :handover_ready, pair)

    commit_id = Ecto.UUID.generate()

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: commit_id,
      protocol_version: 1,
      payload: {:handover_commit, pair}
    })

    assert_control(next, candidate.handler, :handover_cutover_ack, pair)

    Process.exit(worker_a, :kill)
    assert_receive {:DOWN, ^worker_a_monitor, :process, ^worker_a, :killed}, 2_000

    assert_receive {:gateway_action_reply, ^gateway, ^action_a,
                    %{sequence: sequence_a, outcome: {:failure, %{code: :INTERNAL}}}},
                   3_000

    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: action_a,
      protocol_version: 1,
      payload: {:action_receipt, %ActionReceipt{sequence: sequence_a}}
    })

    ExtensionGateway.stop(gateway)
    assert_receive {:DOWN, ^old_monitor, :process, ^old_handler, _reason}, 3_000
    assert Process.alive?(worker_b)
    list_id = Ecto.UUID.generate()

    ExtensionGateway.push(next, %GatewayEnvelope{
      request_id: list_id,
      protocol_version: 1,
      payload:
        {:action_request,
         %Zaq.Engine.Extension.Rpc.Gateway.V1.ActionRequest{
           timeout_ms: 5_000,
           operation: {:list, %ListActions{page_size: 1}}
         }}
    })

    assert_receive {:gateway_action_reply, ^next, ^list_id,
                    %{sequence: list_sequence, outcome: {:listed, %{actions: [_ | _]}}}},
                   3_000

    receipt(next, list_id, list_sequence)

    before_c = MapSet.new(Task.Supervisor.children(action_supervisor))
    action_c = invoke(next, "general.http_request", %{method: "GET", url: url}, :SYNC)
    assert_receive {:http_waiting, http_c}, 2_000
    on_exit(fn -> send(http_c, :release) end)
    [worker_c] = Task.Supervisor.children(action_supervisor) -- MapSet.to_list(before_c)
    worker_c_monitor = Process.monitor(worker_c)
    assert Process.alive?(worker_b)

    saturated_id = invoke(next, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^next, ^saturated_id,
                    %{
                      sequence: saturated_sequence,
                      outcome: {:failure, %{code: :RESOURCE_EXHAUSTED}}
                    }},
                   3_000

    receipt(next, saturated_id, saturated_sequence)

    send(http_b, :release)
    assert_receive {:DOWN, ^worker_b_monitor, :process, ^worker_b, :normal}, 3_000

    before_d = MapSet.new(Task.Supervisor.children(action_supervisor))
    action_d = invoke(next, "general.http_request", %{method: "GET", url: url}, :SYNC)
    assert_receive {:http_waiting, http_d}, 2_000
    on_exit(fn -> send(http_d, :release) end)
    [worker_d] = Task.Supervisor.children(action_supervisor) -- MapSet.to_list(before_d)
    worker_d_monitor = Process.monitor(worker_d)
    assert Process.alive?(worker_c)
    assert Process.alive?(worker_d)

    send(http_c, :release)
    assert_receive {:DOWN, ^worker_c_monitor, :process, ^worker_c, :normal}, 3_000

    assert_receive {:gateway_action_reply, ^next, ^action_c,
                    %{sequence: sequence_c, outcome: {:result_json, _}}},
                   3_000

    receipt(next, action_c, sequence_c)

    send(http_d, :release)
    assert_receive {:DOWN, ^worker_d_monitor, :process, ^worker_d, :normal}, 3_000

    assert_receive {:gateway_action_reply, ^next, ^action_d,
                    %{sequence: sequence_d, outcome: {:result_json, _}}},
                   3_000

    receipt(next, action_d, sequence_d)

    later_list_id = Ecto.UUID.generate()

    ExtensionGateway.push(next, %GatewayEnvelope{
      request_id: later_list_id,
      protocol_version: 1,
      payload:
        {:action_request,
         %Zaq.Engine.Extension.Rpc.Gateway.V1.ActionRequest{
           timeout_ms: 5_000,
           operation: {:list, %ListActions{page_size: 1}}
         }}
    })

    assert_receive {:gateway_action_reply, ^next, ^later_list_id,
                    %{sequence: later_sequence, outcome: {:listed, %{actions: [_ | _]}}}},
                   3_000

    receipt(next, later_list_id, later_sequence)
    refute_receive {:gateway_action_reply, ^next, ^action_b, _}, 0
    assert Process.alive?(candidate_handler)
    assert Process.alive?(runtime)
  end

  @tag max_concurrent: 1
  test "a reconnect fences an old HTTP completion and does not release its running-worker slot",
       context do
    %{gateway: gateway, runtime: runtime, url: url} = context
    id = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :ASYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^id, %{sequence: 1, outcome: {:relayed, _}}},
                   2_000

    receipt(gateway, id, 1)
    assert_receive {:http_waiting, http}, 2_000

    worker =
      runtime
      |> :sys.get_state()
      |> Map.fetch!(:actions)
      |> Map.fetch!(:workers)
      |> Map.values()
      |> hd()

    monitor = Process.monitor(worker.pid)
    assert_receive {:gateway_connected, ^gateway, first_connection}, 1_000
    receipt(gateway, id, 0)
    assert_receive {:gateway_rejection, ^gateway, %{code: :INVALID_ENVELOPE}}, 2_000
    assert_receive {:gateway_connected, ^gateway, next_connection}, 2_000
    assert first_connection != next_connection
    assert_receive {:gateway_request, ^gateway, ^next_connection, _}, 2_000
    busy_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^busy_id,
                    %{sequence: 1, outcome: {:failure, %{code: :RESOURCE_EXHAUSTED}}}},
                   2_000

    receipt(gateway, busy_id, 1)
    send(http, :release)
    assert_receive {:DOWN, ^monitor, :process, _, _}, 2_000
    refute_receive {:gateway_action_reply, ^gateway, ^id, _}
    next_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^next_id,
                    %{sequence: 2, outcome: {:result_json, _}}},
                   2_000

    receipt(gateway, next_id, 2)
  end

  @tag max_concurrent: 1, max_unreceipted_bytes: 262_656
  test "a worker surviving runtime restart still holds capacity and its result never reaches the new stream",
       %{gateway: gateway, runtime: runtime, url: url} do
    id = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :ASYNC)
    assert_receive {:gateway_connected, ^gateway, first}, 2_000

    assert_receive {:gateway_action_reply, ^gateway, ^id, %{sequence: 1, outcome: {:relayed, _}}},
                   2_000

    receipt(gateway, id, 1)
    assert_receive {:http_waiting, http}, 2_000
    worker = :sys.get_state(runtime).actions.workers |> Map.values() |> hd()
    worker_monitor = Process.monitor(worker.pid)
    runtime_monitor = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^runtime_monitor, :process, ^runtime, :killed}, 2_000

    assert_receive {:gateway_connected, ^gateway, replacement}, 2_000
    refute replacement == first
    assert_receive {:gateway_request, ^gateway, ^replacement, _}, 2_000

    busy_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^busy_id,
                    %{sequence: 1, outcome: {:failure, %{code: :RESOURCE_EXHAUSTED}}}},
                   2_000

    receipt(gateway, busy_id, 1)
    send(http, :release)
    assert_receive {:DOWN, ^worker_monitor, :process, _, _}, 2_000
    next_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^next_id,
                    %{sequence: 2, outcome: {:result_json, _}}},
                   2_000

    receipt(gateway, next_id, 2)
    refute_receive {:gateway_action_reply, ^gateway, ^id, _}
  end

  @tag max_concurrent: 1, max_unreceipted_bytes: 262_656
  test "a known rejection fits in the small credit left by a running worker",
       %{gateway: gateway, url: url} do
    id = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :ASYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^id, %{sequence: 1, outcome: {:relayed, _}}},
                   2_000

    receipt(gateway, id, 1)
    assert_receive {:http_waiting, http}, 2_000
    busy_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^busy_id,
                    %{sequence: 2, outcome: {:failure, %{code: :RESOURCE_EXHAUSTED}}}},
                   2_000

    receipt(gateway, busy_id, 2)
    send(http, :release)

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: 3, outcome: {:result_json, _}}},
                   2_000

    receipt(gateway, id, 3)
    refute_received {:gateway_rejection, ^gateway, _}
  end

  test "a replacement runtime rejects a live invocation ID even with a free worker slot",
       %{gateway: gateway, runtime: runtime, url: url} do
    id = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :ASYNC)
    assert_receive {:gateway_connected, ^gateway, first}, 2_000

    assert_receive {:gateway_action_reply, ^gateway, ^id, %{sequence: 1, outcome: {:relayed, _}}},
                   2_000

    receipt(gateway, id, 1)
    assert_receive {:http_waiting, http}, 2_000
    worker = :sys.get_state(runtime).actions.workers |> Map.values() |> hd()
    worker_monitor = Process.monitor(worker.pid)
    runtime_monitor = Process.monitor(runtime)
    Process.exit(runtime, :kill)
    assert_receive {:DOWN, ^runtime_monitor, :process, ^runtime, :killed}, 2_000
    assert_receive {:gateway_connected, ^gateway, replacement}, 2_000
    refute replacement == first
    assert_receive {:gateway_request, ^gateway, ^replacement, _}, 2_000

    fresh_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^fresh_id,
                    %{sequence: 1, outcome: {:result_json, _}}},
                   2_000

    receipt(gateway, fresh_id, 1)
    push_invocation(gateway, id, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC, 5_000)
    assert_receive {:gateway_rejection, ^gateway, %{code: :INVALID_ENVELOPE}}, 2_000
    assert Process.alive?(worker.pid)
    send(http, :release)
    assert_receive {:DOWN, ^worker_monitor, :process, _, _}, 2_000
    refute_received {:gateway_action_reply, ^gateway, ^id, _}
  end

  @tag max_unreceipted_bytes: 262_656
  test "lack of full reply credit returns a bounded failure while the original request completes",
       %{gateway: gateway, url: url} do
    id = invoke(gateway, "general.http_request", %{method: "GET", url: url}, :SYNC)
    assert_receive {:http_waiting, http}, 2_000
    rejected_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :ASYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^rejected_id,
                    %{sequence: 1, outcome: {:failure, failure}}},
                   2_000

    assert failure.code == :RESOURCE_EXHAUSTED
    refute failure.effects_may_have_occurred
    receipt(gateway, rejected_id, 1)
    send(http, :release)

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: 2, outcome: {:result_json, _}}},
                   2_000

    receipt(gateway, id, 2)
    fresh_id = invoke(gateway, "arithmetic.add", %{value: 2.0, amount: 3.0}, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^fresh_id,
                    %{sequence: 3, outcome: {:result_json, _}}},
                   2_000

    receipt(gateway, fresh_id, 3)
    refute_received {:gateway_rejection, ^gateway, _}
  end

  defp invoke(gateway, key, params, mode, timeout_ms \\ 5_000) do
    id = Ecto.UUID.generate()
    push_invocation(gateway, id, key, params, mode, timeout_ms)
    id
  end

  defp setting_action(gateway, action, params) do
    id = invoke(gateway, action, params, :SYNC)

    assert_receive {:gateway_action_reply, ^gateway, ^id,
                    %{sequence: sequence, outcome: outcome}},
                   2_000

    receipt(gateway, id, sequence)

    case outcome do
      {:result_json, json} -> {:result_json, Jason.decode!(json)}
      failure -> failure
    end
  end

  defp config_action(gateway, action, params),
    do: setting_action(gateway, "system." <> action, params)

  defp http_management(gateway, action, params),
    do: setting_action(gateway, "http." <> action, params)

  defp push_invocation(gateway, id, key, params, mode, timeout_ms, opts \\ []) do
    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: id,
      protocol_version: 1,
      payload:
        {:action_request,
         %ActionRequest{
           timeout_ms: timeout_ms,
           interrupt_on_timeout: Keyword.get(opts, :interrupt_on_timeout, false),
           operation:
             {:execute,
              %ExecuteAction{key: key, arguments_json: Jason.encode!(params), mode: mode}}
         }}
    })
  end

  defp receipt(gateway, id, sequence) do
    ExtensionGateway.push(gateway, %GatewayEnvelope{
      request_id: id,
      protocol_version: 1,
      payload: {:action_receipt, %ActionReceipt{sequence: sequence}}
    })
  end

  defp await_handover_hello(gateway) do
    assert_receive {:gateway_client_hello, ^gateway, handler, hello_id, offer}, 3_000
    assert_receive {:gateway_server_hello, ^gateway, ^handler, ^hello_id, server_hello}, 3_000
    monitor = Process.monitor(handler)
    on_exit(fn -> Process.demonitor(monitor, [:flush]) end)

    %{
      handler: handler,
      monitor: monitor,
      offer: offer,
      managed: server_hello.managed_tls
    }
  end

  defp manifest_generation(shared_root: directory) do
    directory
    |> Path.join("current/manifest")
    |> File.read!()
    |> Jason.decode!()
    |> Map.fetch!("credential_generation")
  end

  defp assert_control(gateway, handler, kind, pair) do
    assert_receive {:gateway_control, ^gateway, ^handler, id, ^kind, actual}, 3_000
    assert id != ""
    assert actual == pair
    id
  end
end
