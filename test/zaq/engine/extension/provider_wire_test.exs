defmodule Zaq.Engine.Extension.ProviderWireTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.{ActionProtocol, Protocol, ProviderFraming}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionFailure,
    ActionReceipt,
    ActionReply,
    ActionRequest,
    ExecuteAction,
    ExternalActionContext,
    GatewayActionCatalog,
    GatewayEnvelope,
    GatewayHello,
    ZaqEnvelope
  }

  alias Zaq.ExtensionGateway.ValidationVectors

  @id "00000000-0000-4000-8000-000000000001"

  test "provider validation carries argument names and diagnostic separately" do
    vectors = ValidationVectors.load()
    bytes = vectors["zaq_failure_envelope"]

    frame = GatewayEnvelope.decode(bytes)
    assert {:provider_action_reply, %{outcome: {:failure, failure}}} = frame.payload
    assert failure.code == :INVALID_ARGUMENT
    refute failure.effects_may_have_occurred
    assert failure.safe_message == "Check arguments."

    assert [
             %{argument: "count", message: "Use at least one."},
             %{argument: "name", message: "Enter a label."}
           ] = failure.argument_issues

    assert GatewayEnvelope.encode(frame) == bytes

    bare = ActionFailure.decode(vectors["bare_failure"])
    rich = ActionFailure.decode(vectors["argument_issues"])
    assert bare == %{rich | argument_issues: []}
    assert Enum.map(rich.argument_issues, & &1.argument) == ~w(schema_name mode)
    assert ActionFailure.encode(bare) == vectors["bare_failure"]
    assert ActionFailure.encode(rich) == vectors["argument_issues"]
  end

  test "UI and reverse providers require exactly one validation selection" do
    hello = %GatewayHello{
      capabilities: ~w(health.v1 actions.v1 actions.providers.v1 validation.v1),
      selected_version: 1,
      max_envelope_bytes: 65_536
    }

    frame = %GatewayEnvelope{request_id: @id, protocol_version: 1, payload: {:hello, hello}}

    for caps <- [
          ~w(health.v1 ui.v1),
          ~w(health.v1 actions.v1 actions.providers.v1),
          ~w(health.v1 ui.v1 actions.v1 actions.providers.v1)
        ] do
      selected = %{hello | capabilities: ["validation.v1" | caps]}
      assert {:ok, 65_536} = Protocol.negotiate(%{frame | payload: {:hello, selected}}, @id, true)

      for invalid <- [caps, ["validation.v1" | selected.capabilities]] do
        assert {:error, :invalid_envelope} =
                 Protocol.negotiate(
                   %{frame | payload: {:hello, %{hello | capabilities: invalid}}},
                   @id,
                   true
                 )
      end
    end

    for caps <- [~w(health.v1), ~w(health.v1 actions.v1)] do
      assert {:ok, 65_536} =
               Protocol.negotiate(
                 %{frame | payload: {:hello, %{hello | capabilities: caps}}},
                 @id
               )

      invalid = %{hello | capabilities: ["validation.v1" | caps]}

      assert {:error, :invalid_envelope} =
               Protocol.negotiate(%{frame | payload: {:hello, invalid}}, @id)
    end
  end

  test "reciprocal Gateway request fixtures preserve presence in both execution modes" do
    frames = reciprocal_frames()
    empty = %ExternalActionContext{}

    for {prefix, mode} <- [{"sync", :SYNC}, {"async", :ASYNC}] do
      assert {7, nil} = reciprocal_request(frames, "#{prefix}-absent", mode)
      assert {7, ^empty} = reciprocal_request(frames, "#{prefix}-empty", mode)

      assert {7, %ExternalActionContext{is_dm: false, workflow_step_index: 0}} =
               reciprocal_request(frames, "#{prefix}-full", mode)

      assert {0, ^empty} = reciprocal_request(frames, "#{prefix}-zero-revision", mode)
      assert {nil, ^empty} = reciprocal_request(frames, "#{prefix}-no-revision", mode)
    end
  end

  test "reciprocal Gateway reply, receipt and catalog fixtures round trip on their own carriers" do
    frames = reciprocal_frames()

    assert {:provider_action_reply, %ActionReply{sequence: 1, outcome: {:result_json, "{}"}}} =
             round_trip(frames["reply"], GatewayEnvelope)

    assert {:provider_action_receipt, %ActionReceipt{sequence: 1}} =
             round_trip(frames["receipt"], ZaqEnvelope)

    assert {:gateway_action_catalog, %GatewayActionCatalog{revision: 7, actions: [_]}} =
             round_trip(frames["catalog"], GatewayEnvelope)

    assert {:gateway_action_catalog, %GatewayActionCatalog{revision: 8, actions: []}} =
             round_trip(frames["withdraw"], GatewayEnvelope)
  end

  test "Gateway permission fixtures preserve authority, independent declarations and all-of links" do
    frames = reciprocal_frames()

    assert {:gateway_action_catalog, %GatewayActionCatalog{authoritative: true} = wire} =
             round_trip(frames["permissions"], GatewayEnvelope)

    definitions = Map.new(wire.permissions, &{&1.key, &1})
    assert definitions["gateway.reports.read"].available
    refute definitions["gateway.reports.manage"].available

    assert [[], ~w(gateway.reports.export gateway.reports.read)] =
             Enum.map(wire.actions, & &1.required_permissions)

    assert {:gateway_action_catalog,
            %GatewayActionCatalog{authoritative: true, actions: [], permissions: []}} =
             round_trip(frames["permissions-removed"], GatewayEnvelope)
  end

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
      capabilities: ~w(health.v1 actions.v1 actions.providers.v1 validation.v1),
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
    assert Enum.count(caps, &(&1 == "validation.v1")) == 1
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

  defp reciprocal_frames do
    "test/support/extension_gateway/provider-wire.txt"
    |> File.stream!()
    |> Stream.reject(&String.starts_with?(&1, "#"))
    |> Map.new(fn line ->
      [name, hex] = String.split(line)
      {name, Base.decode16!(hex, case: :lower)}
    end)
  end

  defp reciprocal_request(frames, name, mode) do
    assert {:provider_action_request,
            %ActionRequest{
              provider_catalog_revision: revision,
              operation: {:execute, %ExecuteAction{mode: ^mode, context: context}}
            }} = round_trip(Map.fetch!(frames, name), ZaqEnvelope)

    {revision, context}
  end

  defp round_trip(bytes, envelope) do
    frame = envelope.decode(bytes)
    assert %{request_id: @id, protocol_version: 1} = frame
    assert envelope.encode(frame) == bytes
    frame.payload
  end
end
