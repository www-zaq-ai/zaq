defmodule Zaq.Engine.Extension.UIWireTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    GatewayEnvelope,
    UiArgument,
    UiContent,
    UiFormValues,
    UiInteract,
    UiManifestInvalidated,
    UiNode,
    UiPayload,
    UiRegion,
    UiReply,
    UiRequest,
    UiValue,
    UiView,
    ZaqEnvelope
  }

  @peer_vectors "test/support/extension_gateway/ui-v1-wire.json"
  @current_vectors "test/support/extension_gateway/ui-wire-24.json"
  @zaq_vectors "test/support/extension_gateway/ui-zaq-wire-24.json"
  @request_id "00000000-0000-4000-8000-000000000033"

  test "draft 1 vectors retain their envelope tags and surviving payloads" do
    expected = %{
      "legacy_license_list" => {:license_request, [:list]},
      "legacy_license_reply" => {:license_reply, [:list]},
      "legacy_health" => {:health_request, []},
      "offer_ui" => {:hello, []},
      "select_ui" => {:hello, []},
      "discover" => {:ui_request, [:discover]},
      "manifest" => {:ui_reply, [:manifest]},
      "render_deep_link" => {:ui_request, [:render]},
      "view" => {:ui_reply, [:view]},
      "interact_values" => {:ui_request, [:interact]},
      "interact_file" => {:ui_request, [:interact]},
      "file_limit" => {:ui_request, [:interact]},
      "file_over_limit" => {:ui_request, [:interact]},
      "interact_fetch_deadline" => {:ui_request, [:interact]},
      "replacement" => {:ui_reply, []},
      "field_validation" => {:ui_reply, []},
      "confirmation" => {:ui_reply, []},
      "navigate_declared_page" => {:ui_reply, []},
      "open_drawer" => {:ui_reply, []},
      "close_drawer" => {:ui_reply, []},
      "acknowledged" => {:ui_reply, []},
      "stale" => {:ui_reply, []},
      "outcome_unknown" => {:ui_reply, []},
      "invalidation" => {:ui_manifest_invalidated, []},
      "cyclic_tree" => {:ui_reply, [:view]},
      "missing_node_reference" => {:ui_reply, [:view]},
      "too_deep" => {:ui_reply, [:view]},
      "unknown_primitive" => {:ui_reply, [:view]},
      "duplicate_field" => {:ui_request, [:interact]},
      "empty_value" => {:ui_request, [:interact]},
      "non_finite_number" => {:ui_request, [:interact]}
    }

    vectors = load_vectors(@peer_vectors)

    assert (Map.keys(vectors) -- Map.keys(expected)) |> Enum.sort() ==
             ["truncated_envelope", "unknown_envelope_tag"]

    for {name, {payload, variants}} <- expected do
      {codec, bytes} = Map.fetch!(vectors, name)

      assert %{protocol_version: 1, payload: {^payload, message}} = frame = codec.decode(bytes),
             name

      assert variants_match?(message, variants), name

      if name in ~w(discover manifest view replacement field_validation confirmation navigate_declared_page open_drawer close_drawer acknowledged stale outcome_unknown cyclic_tree missing_node_reference too_deep unknown_primitive) do
        # Retired fields may be reordered or dropped by a codec.
        assert recognized(codec.decode(codec.encode(frame))) == recognized(frame), name
      else
        assert codec.encode(frame) == bytes, name
      end
    end

    frames = decode_vectors(vectors)

    for name <-
          ~w(replacement field_validation confirmation navigate_declared_page open_drawer close_drawer acknowledged stale outcome_unknown) do
      assert %UiReply{outcome: nil, mutation_status: nil} = reply(frames, name)
    end

    for name <- ~w(interact_file file_limit file_over_limit) do
      assert %UiInteract{submission: nil} = message(frames, name)
    end

    assert %UiView{nodes: [%UiNode{renderer_key: "", regions: [], content: nil}]} =
             message(frames, "unknown_primitive")
  end

  test "reply vectors retain the request correlation while invalidation has its own ID" do
    frames = @peer_vectors |> load_vectors() |> decode_vectors()

    for {request, reply} <- [
          {"legacy_license_list", "legacy_license_reply"},
          {"offer_ui", "select_ui"},
          {"discover", "manifest"},
          {"render_deep_link", "view"},
          {"interact_values", "replacement"},
          {"interact_values", "field_validation"},
          {"interact_fetch_deadline", "outcome_unknown"}
        ] do
      assert frames[request].request_id == frames[reply].request_id
    end

    %{request_id: invalidation_id, payload: {:ui_manifest_invalidated, invalidation}} =
      frames["invalidation"]

    assert invalidation.manifest_revision == "m2"

    refute Enum.any?(Map.delete(frames, "invalidation"), fn {_name, frame} ->
             frame.request_id == invalidation_id
           end)
  end

  test "present typed values and legacy request deadlines survive the Gateway wire format" do
    frames = @peer_vectors |> load_vectors() |> decode_vectors()
    request = frames["interact_values"]

    assert %UiRequest{timeout_ms: 30_000} = elem(request.payload, 1)

    assert %UiInteract{
             manifest_revision: "m1",
             operator_scope: "op1",
             view_handle: "v1",
             view_revision: "r1",
             control_handle: "save",
             submission: {:values, %UiFormValues{fields: fields}}
           } = message(frames, "interact_values")

    assert Enum.map(fields, &{&1.id, &1.value.value}) == [
             {"enabled", {:boolean_value, false}},
             {"limit", {:integer_value, 0}},
             {"label", {:string_value, ""}}
           ]

    assert %UiView{nodes: [display]} = message(composable_frames(), "display_utc_upper_boundary")

    assert %UiNode{content: %UiContent{value: %UiValue{value: {:utc_seconds, 253_402_300_799}}}} =
             display

    epoch = put_in(display.content.value.value, {:utc_seconds, 0})
    assert UiNode.decode(UiNode.encode(epoch)) == epoch

    assert %{payload: {:ui_request, %UiRequest{timeout_ms: 35_000}}} =
             frames["interact_fetch_deadline"]
  end

  test "semantic negatives retain the offending data for validation after decoding" do
    frames = @peer_vectors |> load_vectors() |> decode_vectors()

    field_ids = frames |> submitted_fields("duplicate_field") |> Enum.map(& &1.id)
    assert field_ids == ["enabled", "limit", "label", "enabled"]
    assert [%UiArgument{value: %UiValue{value: nil}}] = submitted_fields(frames, "empty_value")

    assert [%UiArgument{value: %UiValue{value: {:number_value, :infinity}}}] =
             submitted_fields(frames, "non_finite_number")
  end

  test "unknown envelope tags never become operations and truncated frames fail decoding" do
    vectors = load_vectors(@peer_vectors)
    {ZaqEnvelope, unknown} = vectors["unknown_envelope_tag"]
    {GatewayEnvelope, truncated} = vectors["truncated_envelope"]

    assert %ZaqEnvelope{payload: nil} = ZaqEnvelope.decode(unknown)
    assert_raise Protobuf.DecodeError, fn -> GatewayEnvelope.decode(truncated) end
  end

  test "24-message vectors round-trip with the agreed carriers" do
    entries = fixture_entries(@current_vectors)
    vectors = wire_vectors(entries)
    assert length(entries) == 240 and map_size(vectors) == 240

    historical =
      ~w(divider_ignored_retired_display old_table_missing_regions old_field_missing_input retired_manifest retired_scalar_form retired_file_exact_bytes retired_confirmation_stale_not_executed retired_fetch_partial_known retired_layout retired_accept)

    for %{"name" => name, "direction" => direction} = vector <- entries do
      {codec, bytes} = Map.fetch!(vectors, name)
      assert %{protocol_version: 1, payload: {kind, _}} = frame = codec.decode(bytes), name
      assert frame.request_id != "", name
      assert Enum.all?(Map.get(vector, "after", []), &Map.has_key?(vectors, &1)), name

      case direction do
        "zaq" -> assert kind == :ui_request, name
        "gateway" -> assert kind in [:ui_reply, :ui_manifest_invalidated], name
      end

      if name in historical do
        assert vector["historical_fields"] == true, name
        assert recognized(codec.decode(codec.encode(frame))) == recognized(frame), name
      else
        refute vector["historical_fields"], name
        assert codec.encode(frame) == bytes, name
      end
    end
  end

  test "renderer versions are selected from exact offers, independently of slot keys" do
    frames = composable_frames()
    discover = message(frames, "discover")
    manifest = message(frames, "manifest")

    assert frames["discover"].request_id == frames["manifest"].request_id

    assert Enum.any?(discover.slots, &(&1.key == "system-config.tabs"))

    assert Enum.any?(hd(manifest.providers).declarations, fn declaration ->
             declaration.role == :DECLARATION_ROLE_CONTRIBUTION and
               declaration.slot.key == "system-config.tabs"
           end)

    offers = discover.renderer_offers
    offered = MapSet.new(offers, &{&1.key, &1.version})
    selected = manifest.selected_renderers
    assert MapSet.size(offered) == length(offers) and length(offers) == 35
    assert MapSet.member?(offered, {"zaq.group.accordion", 1})
    refute MapSet.member?(offered, {"system-config.tabs", 1})
    assert Enum.all?(selected, &MapSet.member?(offered, {&1.key, &1.version}))
    assert Enum.uniq_by(selected, & &1.key) == selected

    unknown = message(frames, "unknown_renderer").selected_renderers
    refute Enum.any?(offers, &(&1.key == List.last(unknown).key))

    unoffered = message(frames, "unoffered_renderer_version").selected_renderers
    assert Enum.any?(unoffered, &(&1.key == "zaq.field.radio" and &1.version == 2))
    assert MapSet.member?(offered, {"zaq.field.radio", 1})
    refute MapSet.member?(offered, {"zaq.field.radio", 2})

    duplicate = message(frames, "duplicate_renderer_selection").selected_renderers
    assert Enum.count(duplicate, &(&1.key == "zaq.field.radio")) == 2
    assert length(message(frames, "renderer_selection_limit").selected_renderers) == 65
    assert length(message(frames, "renderer_offer_limit").renderer_offers) == 65

    assert %{renderer_offers: [long_offer | _]} =
             message(frames, "renderer_key_too_long")

    assert byte_size(long_offer.key) == 129

    assert %{nodes: [%{renderer_key: unselected}]} = message(frames, "unselected_renderer")
    assert MapSet.member?(offered, {unselected, 1})
    refute Enum.any?(selected, &(&1.key == unselected))
  end

  test "retired fields stay inert while known empty records remain present" do
    frames = composable_frames()

    assert recognized(message(frames, "divider")) ==
             recognized(message(frames, "divider_ignored_retired_display"))

    assert %{nodes: [%{renderer_key: "zaq.table.native", regions: []}]} =
             message(frames, "old_table_missing_regions")

    assert %{nodes: [%{renderer_key: "zaq.field.text", binding: nil}]} =
             message(frames, "old_field_missing_input")

    assert %{providers: [%{declarations: []} | _]} = message(frames, "retired_manifest")
    assert Enum.all?(message(frames, "retired_scalar_form").nodes, &is_nil(&1.binding))
    assert %{submission: nil} = message(frames, "retired_file_exact_bytes")

    for name <- ~w(retired_confirmation_stale_not_executed retired_fetch_partial_known) do
      assert %UiReply{outcome: nil, mutation_status: nil, item_outcomes: []} = reply(frames, name)
    end

    assert %{nodes: [%{grid_columns: nil} | _]} = message(frames, "retired_layout")

    assert %{nodes: [%{content: %UiContent{}}]} =
             message(frames, "divider_forbidden_empty_content")

    assert %{nodes: [%{control: %_{}}]} = message(frames, "link_forbidden_empty_control")

    accordion = message(frames, "local_accordion")
    assert [%{renderer_key: "zaq.group.accordion", control: nil} = wrapper | _] = accordion.nodes
    assert region(wrapper, "header") == [2]
    assert [%{control: %_{}} | _] = message(frames, "accordion_forbidden_control").nodes
  end

  test "native history fits the wire and node budgets with named reads and typed parameters" do
    vectors = load_vectors(@current_vectors)
    frames = decode_vectors(vectors)
    history = message(frames, "history_twenty_rows")
    assert frames["render_history"].request_id == frames["history_twenty_rows"].request_id

    assert %{target: %{destination: {:contribution_id, "history"}}} =
             message(frames, "render_history")

    assert {GatewayEnvelope, bytes} = Map.fetch!(vectors, "history_twenty_rows")
    assert byte_size(bytes) == 3_684
    assert length(history.nodes) == 88
    nodes = Map.new(history.nodes, &{&1.node_id, &1})
    assert map_size(nodes) == length(history.nodes)
    regions = Enum.flat_map(history.nodes, & &1.regions)
    assert length(regions) == 26
    assert length(Enum.flat_map(regions, & &1.child_ids)) == 87
    assert depth(nodes, history.root_node_id) == 4

    assert [table_id] = region(nodes[history.root_node_id], "body")
    assert %{renderer_key: "zaq.table.native"} = table = nodes[table_id]
    assert [pagination_id] = region(table, "footer")
    assert %{renderer_key: "zaq.group.pagination"} = nodes[pagination_id]

    assert [header_id] = region(table, "header")

    assert Enum.map(region(nodes[header_id], "cells"), &nodes[&1].content.text) ==
             ["License", "State", "Details"]

    rows = region(table, "body")
    assert length(rows) == 20

    for row_id <- rows do
      assert %{renderer_key: "zaq.group.table-row"} = row = nodes[row_id]
      assert [_, _, details_id] = region(row, "cells")

      assert %{control: %{action: :READ, submit: :NO_SUBMISSION}} = nodes[details_id]
    end

    assert %{nodes: [_, empty_table | _]} = message(frames, "history_empty_body")
    assert region(empty_table, "body") == []

    assert %{nodes: invalid_nodes} = message(frames, "history_column_mismatch")
    assert length(region(Enum.at(invalid_nodes, 6), "cells")) == 2

    assert Enum.any?(message(frames, "history_wrapped_mutation").nodes, fn node ->
             match?(%{action: :MUTATE}, node.control)
           end)

    assert length(message(frames, "too_many_nodes").nodes) == 257
    assert %{locale: "fr-CA", target: target} = message(frames, "render_record")
    assert target.destination == {:page_id, "record"}

    assert Enum.map(target.parameters, & &1.value.value) == [
             {:integer_value, 0},
             {:date_iso, "0001-01-01"}
           ]

    assert %{nodes: [%{renderer_key: "zaq.link.named", target: ^target, control: nil}]} =
             message(frames, "named_link")
  end

  test "graph negatives retain the offending references and named regions" do
    frames = composable_frames()
    assert %UiView{root_node_id: root, nodes: [cyclic]} = message(frames, "cyclic_tree")
    assert region(cyclic, "body") == [root]
    assert %UiView{nodes: [dangling | _] = nodes} = message(frames, "dangling_reference")
    assert [missing] = region(dangling, "body")
    refute Enum.any?(nodes, &(&1.node_id == missing))
    assert length(message(frames, "too_deep").nodes) == 9

    assert [%{regions: [%{name: name}, %{name: name}]} | _] =
             message(frames, "duplicate_region").nodes

    assert [%{regions: regions} | _] = message(frames, "duplicate_child_reference").nodes
    refs = Enum.flat_map(regions, & &1.child_ids)
    assert Enum.uniq(refs) != refs

    assert [%{regions: [%{name: unknown}]} | _] = message(frames, "unknown_region").nodes
    refute unknown == "body"

    assert Enum.any?(
             message(frames, "too_many_regions_in_node").nodes,
             &(length(&1.regions) == 5)
           )

    regions = Enum.flat_map(message(frames, "too_many_regions_in_view").nodes, & &1.regions)
    assert length(regions) > 256

    regions = Enum.flat_map(message(frames, "too_many_child_references").nodes, & &1.regions)
    assert length(Enum.flat_map(regions, & &1.child_ids)) > 255
  end

  test "incompatible input kinds and bounds remain typed after decoding" do
    frames = composable_frames()

    assert Enum.any?(message(frames, "scalar_kind_mismatch").nodes, fn node ->
             match?(
               %{renderer_key: "zaq.field.text", binding: %{value_kind: :UI_VALUE_KIND_INTEGER}},
               node
             )
           end)

    assert Enum.any?(message(frames, "single_choice_wrong_bound").nodes, fn node ->
             match?(%{renderer_key: "zaq.field.radio", binding: %{max_selected: 2}}, node)
           end)
  end

  test "native forms reuse typed data without losing presence, bounds or file bytes" do
    frames = composable_frames()
    native = message(frames, "scalar_form")
    assert [form, switch, radio | rest] = native.nodes
    assert region(form, "footer") == [9]
    assert switch.binding.initial.value == {:boolean_value, false}

    assert message(frames, "checkbox_same_data") ==
             %{
               native
               | nodes: [form, %{switch | renderer_key: "zaq.field.checkbox"}, radio | rest]
             }

    assert message(frames, "radio_same_data") ==
             %{
               native
               | nodes: [
                   form,
                   switch,
                   %{radio | renderer_key: "zaq.field.segmented-radio"} | rest
                 ]
             }

    assert radio.binding.value_kind == :UI_VALUE_KIND_SELECTION
    assert radio.binding.max_selected == 1

    assert Enum.at(message(frames, "single_choice_missing_bounds").nodes, 2).binding.max_selected ==
             nil

    assert %{binding: %{confidential: true, initial: nil}} =
             Enum.find(rest, &(&1.renderer_key == "zaq.field.password"))

    assert %{binding: %{confidential: true, initial: %UiValue{}}} =
             Enum.find(
               message(frames, "password_prefilled").nodes,
               &(&1.renderer_key == "zaq.field.password")
             )

    assert %{
             "active" => {:boolean_value, false},
             "count" => {:integer_value, 0},
             "day" => {:date_iso, "2000-02-29"},
             "color" => {:selection, %{option_ids: ["blue"]}},
             "many" => {:selection, %{option_ids: []}}
           } =
             values =
             Map.new(
               submitted_fields(frames, "form_subset_omits_optional"),
               &{&1.id, &1.value.value}
             )

    refute Map.has_key?(values, "optional")
    refute Enum.any?(submitted_fields(frames, "form_missing_required"), &(&1.id == "active"))

    assert %{submission: nil} = message(frames, "values_absent")

    assert %{submission: {:values, %UiFormValues{fields: [], protected_text: []}}} =
             message(frames, "values_present_empty")
  end

  test "opaque binary uploads retain exact bytes and explicit absence" do
    frames = composable_frames()
    assert [_, file, upload] = message(frames, "file_form").nodes

    assert %{
             role: :BINDING_ROLE_FILE_INPUT,
             extension: ".zaqlic",
             max_bytes: 32_768,
             value_kind: nil
           } = file.binding

    assert %{submit: :FORM_FILE} = upload.control

    assert %{submission: {:file_payload, %UiPayload{data: nil}}} =
             message(frames, "file_absent_data")

    for {name, expected} <- [
          {"file_exact_bytes", <<0, 255, 128, 10>>},
          {"file_empty", <<>>},
          {"file_limit", :binary.copy(<<0xA5>>, 32_768)},
          {"file_over_limit", :binary.copy(<<0xA5>>, 32_769)}
        ] do
      assert %{
               submission:
                 {:file_payload,
                  %UiPayload{binding_id: "file", kind: :PAYLOAD_KIND_BINARY_FILE, data: ^expected}}
             } = message(frames, name)
    end

    assert %{control_handle: "save", submission: {:file_payload, %UiPayload{}}} =
             message(frames, "file_on_scalar_submit")

    assert %{control_handle: "upload", submission: {:values, %UiFormValues{}}} =
             message(frames, "scalar_on_file_submit")

    assert %{submission: {:values, %UiFormValues{fields: []}}} =
             message(frames, "no_submission_with_empty_values")
  end

  test "protected text preserves UTF-8 bytes without merging with ordinary arguments" do
    frames = composable_frames()
    discover = message(frames, "discover_protected")
    manifest = message(frames, "manifest_protected")
    offers = MapSet.new(discover.renderer_offers, &{&1.key, &1.version})
    selected = MapSet.new(manifest.selected_renderers, &{&1.key, &1.version})
    assert hd(manifest.providers).permission_keys == ["inventory.read"]
    assert MapSet.subset?(selected, offers)

    assert MapSet.subset?(
             MapSet.new([
               {"zaq.field.password", 1},
               {"zaq.field.text", 2},
               {"zaq.field.textarea", 2}
             ]),
             selected
           )

    for {name, bytes} <- [
          {"password_empty", <<>>},
          {"password_utf8", "Été"},
          {"protected_invalid_utf8", <<0xC0, 0x80>>},
          {"protected_absent_data", nil}
        ] do
      assert %{
               submission:
                 {:values,
                  %{
                    protected_text: [%UiPayload{kind: :PAYLOAD_KIND_PROTECTED_TEXT, data: ^bytes}]
                  }}
             } = message(frames, name)
    end

    assert %{submission: {:values, %{fields: fields, protected_text: protected}}} =
             message(frames, "stronger_utf8")

    assert Enum.at(protected, 1).data == "e\u0301"
    assert MapSet.disjoint?(MapSet.new(fields, & &1.id), MapSet.new(protected, & &1.binding_id))

    assert %{submission: {:values, %{fields: fields, protected_text: protected}}} =
             message(frames, "mixed_binding")

    refute MapSet.disjoint?(MapSet.new(fields, & &1.id), MapSet.new(protected, & &1.binding_id))
  end

  test "effect markers and typed field results preserve presence independently of receipts" do
    frames = composable_frames()

    assert %UiReply{
             outcome: {:validation_present, true},
             field_outcomes: [
               %{
                 domain: :OUTCOME_DOMAIN_FIELD,
                 binding_id: "color",
                 field_code: :FIELD_CODE_INVALID,
                 ordinal: nil,
                 item_status: nil
               }
             ]
           } = reply(frames, "validation")

    assert %{field_outcomes: [%{ordinal: 0}]} = reply(frames, "validation_mixed")
    assert %{outcome: {:validation_present, false}} = reply(frames, "validation_false")
    assert %{outcome: {:close_drawer, false}} = reply(frames, "close_false")

    assert %{outcome: nil, mutation_status: :MUTATION_STATUS_APPLIED} =
             reply(frames, "receipt_only")

    assert %{outcome: {:ack, false}, mutation_status: :MUTATION_STATUS_APPLIED} =
             reply(frames, "bad_effect_known_receipt")

    assert %{outcome: {:ack, true}, mutation_status: :MUTATION_STATUS_APPLIED} =
             reply(frames, "confirmation_applied")

    assert %{outcome: {:error_code, :ERROR_CODE_OUTCOME_UNKNOWN}} = reply(frames, "fetch_unknown")
  end

  test "drawer effects and nested controls retain the context inputs for validation" do
    frames = composable_frames()
    assert frames["table_read"].request_id == frames["table_drawer_open"].request_id

    assert %UiReply{
             outcome: {:drawer_open, %{destination: {:contribution_id, "details"}}}
           } =
             reply(frames, "table_drawer_open")

    assert %UiReply{outcome: {:close_drawer, true}} = reply(frames, "drawer_close")

    nested_form = message(frames, "table_drawer_nested_form")
    assert nested_form == message(frames, "editable_drawer_authorized_context")
    assert Enum.any?(nested_form.nodes, &(&1.renderer_key == "zaq.form.standard"))

    for name <- ~w(table_drawer_replacement_nested_control dashboard_replacement_nested_control) do
      assert %UiReply{outcome: {:replacement, view}} = reply(frames, name)
      assert %{node_id: id, control: %{action: :MUTATE}} = List.last(view.nodes)
      refute id == view.root_node_id
    end
  end

  test "confirmation and known mutation receipts are distinct from invalidated view state" do
    frames = composable_frames()
    prepare = message(frames, "prepare_confirmation")
    assert frames["prepare_confirmation"].request_id == frames["confirmation_offer"].request_id

    assert %UiReply{
             mutation_status: :MUTATION_STATUS_NOT_EXECUTED,
             outcome: {:confirmation, %{accept_destructive: true, accept_handle: handle}}
           } = reply(frames, "confirmation_offer")

    refute handle == prepare.control_handle

    assert %UiInteract{control_handle: ^handle, submission: nil} =
             accepted = message(frames, "confirmation_accept")

    assert accepted.operator_scope == prepare.operator_scope
    assert accepted.view_revision == prepare.view_revision
    refute frames["confirmation_accept"].request_id == frames["prepare_confirmation"].request_id
    assert %{control_handle: ^handle} = message(frames, "confirmation_spent")

    for {name, kind} <- [
          {"confirmation_with_empty_values", :values},
          {"confirmation_with_file", :file_payload}
        ] do
      assert %UiInteract{control_handle: ^handle, submission: {^kind, _}} = message(frames, name)
    end

    assert %{payload: {:ui_manifest_invalidated, %{manifest_revision: latest}}} =
             frames["manifest_invalidated"]

    assert %UiInteract{control_handle: ^handle, manifest_revision: stale_revision} =
             message(frames, "confirmation_stale")

    refute latest == stale_revision
    stale_reply = frames["confirmation_stale_not_executed"]
    assert frames["confirmation_stale"].request_id == stale_reply.request_id

    assert {:ui_reply,
            %UiReply{
              mutation_status: :MUTATION_STATUS_NOT_EXECUTED,
              outcome: {:error_code, :ERROR_CODE_STALE}
            }} =
             stale_reply.payload

    assert %{payload: {:ui_request, %UiRequest{timeout_ms: 35_000}}, request_id: fetch_id} =
             frames["fetch_dispatched"]

    refute frames["manifest_invalidated"].request_id == fetch_id

    for {name, status} <- [
          {"fetch_partial_known", :ITEM_STATUS_BLOCKED},
          {"fetch_partial_unknown", :ITEM_STATUS_OUTCOME_UNKNOWN}
        ] do
      assert %{request_id: ^fetch_id} = frames[name]

      assert %UiReply{
               mutation_status: :MUTATION_STATUS_PARTIAL,
               item_outcomes: [
                 %{domain: :OUTCOME_DOMAIN_ITEM, ordinal: 1, item_status: :ITEM_STATUS_STAGED},
                 %{domain: :OUTCOME_DOMAIN_ITEM, ordinal: 2, item_status: ^status}
               ],
               outcome: {:replacement, %UiView{manifest_revision: ^stale_revision}},
               notice_content: %UiContent{}
             } = reply(frames, name)
    end
  end

  test "reciprocal Elixir vectors pin a scoped request, known result and invalidation" do
    vectors = load_vectors(@zaq_vectors)

    assert_reciprocal(vectors, "zaq_scalar_submission", %ZaqEnvelope{
      request_id: @request_id,
      protocol_version: 1,
      payload:
        {:ui_request,
         %UiRequest{
           timeout_ms: 20_000,
           operation:
             {:interact,
              %UiInteract{
                manifest_revision: <<0, 1>>,
                operator_scope: <<0, 2>>,
                view_handle: <<0, 3>>,
                view_revision: <<0, 4>>,
                control_handle: <<0, 5>>,
                submission:
                  {:values,
                   %UiFormValues{
                     fields: [
                       %UiArgument{id: "active", value: %UiValue{value: {:boolean_value, false}}},
                       %UiArgument{
                         id: "count",
                         value: %UiValue{value: {:integer_value, -9_223_372_036_854_775_808}}
                       },
                       %UiArgument{id: "title", value: %UiValue{value: {:string_value, "Été"}}}
                     ]
                   }}
              }}
         }}
    })

    assert_reciprocal(vectors, "zaq_known_result", %GatewayEnvelope{
      request_id: @request_id,
      protocol_version: 1,
      payload: {:ui_reply, %UiReply{outcome: {:ack, true}}}
    })

    assert_reciprocal(vectors, "zaq_revision_invalidation", %GatewayEnvelope{
      request_id: "00000000-0000-4000-8000-000000000034",
      protocol_version: 1,
      payload: {:ui_manifest_invalidated, %UiManifestInvalidated{manifest_revision: <<0, 6>>}}
    })
  end

  property "signed 64-bit integers and UTF-8 scalar values retain their types" do
    check all(
            integer <- integer(-9_223_372_036_854_775_808..9_223_372_036_854_775_807),
            text <- string(:printable, max_length: 40),
            boolean <- boolean()
          ) do
      for value <- [integer_value: integer, string_value: text, boolean_value: boolean] do
        scalar = %UiValue{value: value}
        assert scalar |> UiValue.encode() |> UiValue.decode() == scalar
      end
    end
  end

  defp load_vectors(path), do: path |> fixture_entries() |> wire_vectors()

  defp fixture_entries(path) do
    assert %{"format" => 1, "vectors" => vectors} = path |> File.read!() |> Jason.decode!()
    vectors
  end

  defp wire_vectors(vectors) do
    Map.new(vectors, fn %{"name" => name, "direction" => direction, "wire" => segments} ->
      {name, {codec(direction), segments |> Enum.map(&decode_segment/1) |> IO.iodata_to_binary()}}
    end)
  end

  defp decode_vectors(vectors) do
    vectors
    |> Map.delete("truncated_envelope")
    |> Map.new(fn {name, {codec, bytes}} -> {name, codec.decode(bytes)} end)
  end

  defp codec("zaq"), do: ZaqEnvelope
  defp codec("gateway"), do: GatewayEnvelope

  defp decode_segment(%{"repeat_hex" => hex, "times" => times}),
    do: :binary.copy(decode_segment(hex), times)

  defp decode_segment(hex), do: Base.decode16!(hex, case: :lower)

  defp variants_match?(_message, []), do: true

  defp variants_match?(message, [tag | rest]) do
    case Map.get(message, :operation) || Map.get(message, :outcome) do
      {^tag, nested} -> variants_match?(nested, rest)
      _ -> false
    end
  end

  defp message(frames, name) do
    case frames[name].payload do
      {:ui_request, %UiRequest{operation: {_kind, message}}} -> message
      {:ui_reply, %UiReply{outcome: {_kind, message}}} -> message
    end
  end

  defp submitted_fields(frames, name) do
    %UiInteract{submission: {:values, %UiFormValues{fields: fields}}} = message(frames, name)
    fields
  end

  defp composable_frames, do: @current_vectors |> load_vectors() |> decode_vectors()

  defp reply(frames, name) do
    assert %{payload: {:ui_reply, %UiReply{} = reply}} = Map.fetch!(frames, name)
    reply
  end

  defp region(node, name) do
    assert %UiRegion{child_ids: ids} = Enum.find(node.regions, &(&1.name == name))
    ids
  end

  defp depth(nodes, id) do
    nodes
    |> Map.fetch!(id)
    |> Map.fetch!(:regions)
    |> Enum.flat_map(& &1.child_ids)
    |> Enum.map(&depth(nodes, &1))
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  defp recognized(%_{} = message) do
    message
    |> Map.from_struct()
    |> Map.delete(:__unknown_fields__)
    |> Map.new(fn {key, value} -> {key, recognized(value)} end)
  end

  defp recognized({tag, message}), do: {tag, recognized(message)}
  defp recognized(messages) when is_list(messages), do: Enum.map(messages, &recognized/1)
  defp recognized(value), do: value

  defp assert_reciprocal(vectors, name, %codec{} = frame) do
    assert {^codec, bytes} = Map.fetch!(vectors, name)
    assert codec.encode(frame) == bytes
    assert codec.decode(bytes) == frame
  end
end
