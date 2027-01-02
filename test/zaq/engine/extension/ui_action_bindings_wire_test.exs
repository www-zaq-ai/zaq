defmodule Zaq.Engine.Extension.UIActionBindingsWireTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.{Protocol, ProviderCatalog}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    ActionDescription,
    ActionMetadata,
    GatewayActionCatalog,
    GatewayEnvelope,
    GatewayHello,
    ManagedTlsHello,
    UiActionArgument,
    UiActionBindings,
    UiActionSelector,
    UiActionTable,
    UiActionTrigger,
    UiBinding,
    UiReply,
    UiView
  }

  alias Zaq.ExtensionGateway.ValidationVectors

  @id "00000000-0000-4000-8000-000000000001"
  @capability "ui.action-bindings.v1"
  @capabilities ~w(health.v1 actions.v1 actions.providers.v1 ui.v1 tls-handover.v1 validation.v1) ++
                  [@capability]
  @limit 65_536

  # Shared with Gateway bfa696a tests/ui_action_bindings_wire.rs.
  @bound_view_hex "2001327208071239080312240a1f676174657761792e696e76656e746f72792e6974656d2e7265" <>
                    "6769737465721201311a0c0a046e616d6512046e616d652201041a33080412200a1b6761746577" <>
                    "61792e696e76656e746f72792e6974656d2e6c6973741201311a046e616d6520102a056974656d73"

  test "validation decorates declared bounds and keeps field outcomes on their own bindings" do
    vectors = ValidationVectors.load()
    binding_bytes = vectors["zaq_binding_rule"]

    binding = UiBinding.decode(binding_bytes)
    assert binding.minimum.value == {:integer_value, 1}
    assert [%{rule: :MINIMUM, message: "Use at least one."}] = binding.rule_messages
    assert UiBinding.encode(binding) == binding_bytes

    reply_bytes = vectors["zaq_native_fields"]

    reply = UiReply.decode(reply_bytes)
    assert reply.outcome == {:validation_present, true}

    assert [
             %{binding_id: "quantity", field_message: "Use at least one."},
             %{binding_id: "label", field_message: "Enter a label."}
           ] = reply.field_outcomes

    assert UiReply.encode(reply) == reply_bytes
  end

  test "Gateway validation fixtures extend legacy bindings and separate notices from field errors" do
    vectors = ValidationVectors.load()
    legacy = UiBinding.decode(vectors["binding_legacy"])
    rules = UiBinding.decode(vectors["binding_rules"])
    assert legacy == %{rules | rule_messages: []}
    assert Enum.map(rules.rule_messages, & &1.rule) == [:REQUIRED, :MAXIMUM]
    assert UiBinding.encode(legacy) == vectors["binding_legacy"]
    assert UiBinding.encode(rules) == vectors["binding_rules"]

    fields = UiReply.decode(vectors["native_fields"])
    assert Enum.map(fields.field_outcomes, & &1.binding_id) == ~w(host port)

    assert Enum.at(fields.field_outcomes, 1).field_message ==
             List.last(rules.rule_messages).message

    assert UiReply.encode(fields) == vectors["native_fields"]
    notice = UiReply.decode(vectors["replacement_notice"])
    assert notice.mutation_status == :MUTATION_STATUS_NOT_EXECUTED
    assert {:replacement, _} = notice.outcome
    assert notice.notice_content.tone == :ERROR
    assert UiReply.encode(notice) == vectors["replacement_notice"]
  end

  test "action bindings extend the existing view without moving existing wire fields" do
    binding = %UiActionBindings{
      provider_catalog_revision: 7,
      triggers: [
        %UiActionTrigger{
          control_node_id: 3,
          action: %UiActionSelector{key: "gateway.inventory.item.register", version: "1"},
          arguments: [%UiActionArgument{binding_id: "name", argument: "name"}],
          refresh_table_node_ids: [4]
        }
      ],
      tables: [
        %UiActionTable{
          table_node_id: 4,
          action: %UiActionSelector{key: "gateway.inventory.item.list", version: "1"},
          column_properties: ["name"],
          page_size: 16,
          rows_property: "items"
        }
      ]
    }

    view = %UiView{root_node_id: 1, action_bindings: binding}
    golden = Base.decode16!(@bound_view_hex, case: :lower)
    assert UiView.decode(golden) == view
    assert UiView.encode(view) == golden

    assert UiView.encode(%UiView{root_node_id: 1, action_bindings: %UiActionBindings{}}) ==
             <<32, 1, 50, 0>>

    assert UiActionTable.encode(%UiActionTable{rows_property: "items"}) == <<42, 5, "items">>
    assert_raise Protobuf.DecodeError, fn -> UiView.decode(<<50, 2, 8>>) end
  end

  test "provider access at tag 5 distinguishes omitted and explicit enum values" do
    for {access, bytes} <- [
          {nil, <<>>},
          {:PROVIDER_ACCESS_UNSPECIFIED, <<40, 0>>},
          {:PROVIDER_ACCESS_READ_ONLY, <<40, 1>>},
          {:PROVIDER_ACCESS_MUTATING, <<40, 2>>}
        ] do
      assert ActionDescription.encode(%ActionDescription{provider_access: access}) == bytes
      assert %ActionDescription{provider_access: ^access} = ActionDescription.decode(bytes)
    end
  end

  test "bindings require a local offer and all prerequisites on the same managed Hello" do
    assert {:hello, %{capabilities: supported}} = Protocol.hello(@id, nil, true, true).payload
    assert @capability in supported

    for offer <- [Protocol.hello(@id, nil, true), Protocol.hello(@id, nil, false, true)] do
      assert {:hello, %{capabilities: capabilities}} = offer.payload
      refute @capability in capabilities
    end

    hello = %GatewayHello{
      selected_version: 1,
      max_envelope_bytes: @limit,
      capabilities: @capabilities,
      managed_tls: %ManagedTlsHello{stream_id: @id, credential_generation: @id}
    }

    assert {:ok, @limit} = negotiate(hello, true, true)
    assert {:error, :invalid_envelope} = negotiate(hello, true, false)
    assert {:error, :invalid_envelope} = negotiate(hello, false, true)

    for invalid <- [
          %{hello | managed_tls: nil},
          %{hello | max_envelope_bytes: @limit - 1},
          %{hello | capabilities: [@capability | @capabilities]}
          | Enum.map(
              ~w(actions.v1 actions.providers.v1 ui.v1 tls-handover.v1 validation.v1),
              fn missing ->
                %{hello | capabilities: List.delete(@capabilities, missing)}
              end
            )
        ] do
      assert {:error, :invalid_envelope} = negotiate(invalid, true, true)
    end

    unbound = %{hello | capabilities: List.delete(@capabilities, @capability)}
    assert {:ok, @limit} = negotiate(unbound, true, false)
  end

  test "provider metadata is not accepted before bindings are enabled" do
    schema = ~s({"type":"object","properties":{},"required":[],"additionalProperties":false})

    action = %ActionDescription{
      metadata: %ActionMetadata{
        key: "gateway.inventory.item.list",
        version: "1",
        name: "List items",
        description: "Lists the inventory"
      },
      input_schema_json: schema,
      output_schema_json: schema
    }

    previous = %ProviderCatalog{}
    wire = %GatewayActionCatalog{revision: 1, actions: [action], authoritative: true}
    assert {:ok, %ProviderCatalog{revision: 1}} = ProviderCatalog.replace(previous, wire, false)

    for access <- [:PROVIDER_ACCESS_UNSPECIFIED, :PROVIDER_ACCESS_READ_ONLY] do
      assert {:error, :invalid_envelope} =
               ProviderCatalog.replace(
                 previous,
                 %{wire | actions: [%{action | provider_access: access}]},
                 false
               )
    end
  end

  defp negotiate(hello, providers?, bindings?) do
    frame = %GatewayEnvelope{request_id: @id, protocol_version: 1, payload: {:hello, hello}}
    Protocol.negotiate(frame, @id, providers?, bindings?)
  end
end
