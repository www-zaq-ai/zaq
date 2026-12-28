defmodule Zaq.Engine.Extension.ProviderWireTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.{ActionProtocol, Protocol, ProviderFraming}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionRequest,
    ExecuteAction,
    ExternalActionContext,
    GatewayEnvelope,
    GatewayHello,
    ZaqEnvelope
  }

  @id "00000000-0000-4000-8000-000000000001"

  test "reverse Execute carries explicit context, revision, false and zero" do
    for mode <- [:SYNC, :ASYNC], context <- [%{}, %{is_dm: false, workflow_step_index: 0}] do
      context = struct!(ExternalActionContext, context)

      request = %ActionRequest{
        timeout_ms: 100,
        provider_catalog_revision: 7,
        operation:
          {:execute,
           %ExecuteAction{
             key: "gateway.test.read",
             arguments_json: "{}",
             mode: mode,
             context: context
           }}
      }

      envelope = %ZaqEnvelope{
        request_id: @id,
        protocol_version: 1,
        payload: {:provider_action_request, request}
      }

      assert envelope == envelope |> ZaqEnvelope.encode() |> ZaqEnvelope.decode()
    end
  end

  test "native action admission rejects a supplied context or revision, including empty and zero" do
    native = %ExecuteAction{key: "basic.today", arguments_json: "{}", mode: :SYNC}
    limits = ActionProtocol.offer(262_144)

    for {execute, revision} <- [{%{native | context: %ExternalActionContext{}}, nil}, {native, 0}] do
      request = %ActionRequest{
        timeout_ms: 100,
        provider_catalog_revision: revision,
        operation: {:execute, execute}
      }

      assert {:error, :INVALID_ARGUMENT} =
               request
               |> ActionRequest.encode()
               |> ActionRequest.decode()
               |> ActionProtocol.invocation(limits)
    end
  end

  test "provider selection requires an offer, Actions and the envelope floor" do
    hello = %GatewayHello{
      capabilities: ["health.v1", "actions.v1", "actions.providers.v1"],
      selected_version: 1,
      max_envelope_bytes: 65_536
    }

    frame = %GatewayEnvelope{request_id: @id, protocol_version: 1, payload: {:hello, hello}}
    assert {:ok, 65_536} = Protocol.negotiate(frame, @id, true)
    assert {:error, :invalid_envelope} = Protocol.negotiate(frame, @id, false)

    for invalid <- [
          %{hello | max_envelope_bytes: 65_535},
          %{hello | capabilities: hello.capabilities -- ["actions.v1"]}
        ] do
      assert {:error, :invalid_envelope} =
               Protocol.negotiate(%{frame | payload: {:hello, invalid}}, @id, true)
    end

    assert {:hello, %{capabilities: caps}} = Protocol.hello(@id, nil, true).payload
    assert "actions.providers.v1" in caps
    assert {:hello, %{capabilities: caps}} = Protocol.hello(@id).payload
    refute "actions.providers.v1" in caps
  end

  test "competing wire operations cannot hide a provider carrier" do
    metadata = GatewayEnvelope.encode(%GatewayEnvelope{request_id: @id, protocol_version: 1})
    provider = <<0xC2, 0x01, 2, 8, 1>>
    legacy = <<0x5A, 0>>

    assert :provider_catalog = ProviderFraming.classify(metadata <> provider)
    assert :legacy = ProviderFraming.classify(metadata <> legacy)
    assert :invalid_provider = ProviderFraming.classify(metadata <> provider <> legacy)
    assert :invalid_provider = ProviderFraming.classify(metadata <> provider <> provider)
  end
end
