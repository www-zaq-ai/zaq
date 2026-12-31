defmodule Zaq.Engine.Extension.UI.ReplyTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiContent, UiReply, UiView}
  alias Zaq.Engine.Extension.UI.Reply
  alias Zaq.ExtensionGateway.UIVectors

  @bad_validation ~w(validation_false validation_empty validation_applied validation_duplicate
    validation_foreign validation_missing_code validation_unknown_code validation_zero_code
    validation_item validation_mixed validation_unknown_domain validation_over_limit)
  @bad_receipts ~w(fetch_contradictory_outcome fetch_duplicate_ordinal
    fetch_orphan_items fetch_zero_ordinal fetch_missing_ordinal fetch_mixed_item fetch_field_as_item
    fetch_unknown_item fetch_unknown_status fetch_zero_status)
  @bad_read_effects ~w(ack_false close_false notice_only notice_on_error notice_forbidden_value)

  setup_all do
    names =
      @bad_validation ++
        @bad_receipts ++
        @bad_read_effects ++
        ~w(manifest dashboard_read_only ack ack_unchanged drawer_close receipt_only
          bad_effect_known_receipt fetch_unknown fetch_stale fetch_partial_known fetch_partial_unknown
          fetch_three_item_receipt
          validation validation_required confirmation_offer confirmation_default
          confirmation_after_submit confirmation_no_handle confirmation_applied_early)

    %{vectors: UIVectors.load(names)}
  end

  test "read operations admit only their effect and never a receipt", %{vectors: vectors} do
    for {name, operation, effect} <- [
          {"manifest", :discover, :manifest},
          {"dashboard_read_only", :render, :view},
          {"ack", :interact_read, :ack}
        ] do
      assert {:ok, %Reply{receipt: nil, effect: {^effect, _}}} =
               Reply.validate(reply(vectors, name), operation, [])
    end

    assert {:error, :invalid_effect} = Reply.validate(reply(vectors, "ack"), :render, [])

    assert {:error, :invalid_receipt} =
             Reply.validate(reply(vectors, "ack_unchanged"), :interact_read, [])

    assert {:ok, %Reply{effect: {:close_drawer, true}}} =
             Reply.validate(reply(vectors, "drawer_close"), :interact_read, drawer_open?: true)

    assert {:error, :invalid_effect} =
             Reply.validate(reply(vectors, "drawer_close"), :interact_read, [])
  end

  test "keeps valid correlated receipts independently of malformed UI effects", %{
    vectors: vectors
  } do
    assert {:ok, %Reply{effect: nil, receipt: %{status: :MUTATION_STATUS_APPLIED}}} =
             Reply.validate(reply(vectors, "receipt_only"), :interact_mutation, [])

    assert {:ok,
            %Reply{
              effect: {:error, :invalid_marker},
              receipt: %{status: :MUTATION_STATUS_APPLIED},
              notice: nil
            }} =
             Reply.validate(reply(vectors, "bad_effect_known_receipt"), :interact_mutation, [])

    for {name, status} <- [
          {"fetch_partial_known", :ITEM_STATUS_BLOCKED},
          {"fetch_partial_unknown", :ITEM_STATUS_OUTCOME_UNKNOWN}
        ] do
      assert {:ok,
              %Reply{
                effect: {:replacement, _},
                receipt: %{
                  status: :MUTATION_STATUS_PARTIAL,
                  items: [%{ordinal: 1}, %{ordinal: 2, item_status: ^status}]
                }
              }} = Reply.validate(reply(vectors, name), :interact_mutation, [])
    end

    for name <- @bad_receipts do
      assert {:error, :invalid_receipt} =
               Reply.validate(reply(vectors, name), :interact_mutation, []),
             name
    end
  end

  test "accepts up to 16 mutation items and rejects overflow or invalid ordinals", %{
    vectors: vectors
  } do
    wire = reply(vectors, "fetch_three_item_receipt")

    assert {:ok, %Reply{receipt: %{items: [_, _, _]}}} =
             Reply.validate(wire, :interact_mutation, [])

    [first, blocked, _third] = wire.item_outcomes
    items = [first | Enum.map(2..16, &%{blocked | ordinal: &1})]

    assert {:ok, %Reply{receipt: %{items: ^items}}} =
             Reply.validate(%{wire | item_outcomes: items}, :interact_mutation, [])

    overflow = %{blocked | ordinal: 17}

    for rejected <- [items ++ [overflow], [first, overflow]] do
      assert {:error, :invalid_receipt} =
               Reply.validate(%{wire | item_outcomes: rejected}, :interact_mutation, [])
    end
  end

  test "rejects false markers, bare notices and validation outside the current bound fields",
       %{vectors: vectors} do
    opts = [binding_ids: MapSet.new(~w(active color)), submit: :FORM_VALUES, drawer_open?: true]

    for name <- @bad_read_effects do
      assert {:error, _reason} = Reply.validate(reply(vectors, name), :interact_read, opts), name
    end

    for name <- ~w(validation validation_required) do
      wire = reply(vectors, name)

      assert {:ok, %Reply{effect: {:error, :invalid_validation}, fields: []}} =
               Reply.validate(wire, :interact_mutation, opts)

      assert {:ok, %Reply{effect: {:validation_present, true}, fields: [_field]}} =
               Reply.validate(with_field_messages(wire), :interact_mutation, opts),
             name
    end

    assert {:ok, %Reply{effect: {:error, :invalid_validation}, fields: []}} =
             Reply.validate(
               with_field_messages(reply(vectors, "validation")),
               :interact_mutation,
               Keyword.put(opts, :submit, :NO_SUBMISSION)
             )

    for name <- @bad_validation do
      assert {:ok, %Reply{effect: {:error, _reason}, fields: []}} =
               Reply.validate(with_field_messages(reply(vectors, name)), :interact_mutation, opts),
             name
    end
  end

  defp with_field_messages(wire) do
    update_in(
      wire.field_outcomes,
      &Enum.map(&1, fn field -> %{field | field_message: "Check this input."} end)
    )
  end

  test "a rejected form can be replaced with a valid explicit notice" do
    wire = %UiReply{
      mutation_status: :MUTATION_STATUS_NOT_EXECUTED,
      outcome: {:replacement, %UiView{}},
      notice_content: %UiContent{tone: :ERROR, text: "Choose another destination."}
    }

    assert {:ok,
            %Reply{
              notice: nil,
              effect: {:error, _},
              receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED}
            }} =
             Reply.validate(
               %{wire | notice_content: %UiContent{tone: :ERROR}},
               :interact_mutation,
               []
             )

    assert {:ok, %Reply{notice: %{tone: :ERROR}, effect: {:replacement, _}}} =
             Reply.validate(wire, :interact_mutation, [])
  end

  test "field detail is bounded and scoped as a set without losing a valid receipt", %{
    vectors: vectors
  } do
    wire = reply(vectors, "validation")
    [base] = wire.field_outcomes
    scope = [binding_ids: MapSet.new(~w(active color)), submit: :FORM_VALUES]

    fields =
      for id <- ~w(active color),
          do: Map.merge(base, %{binding_id: id, field_message: String.duplicate("é", 128)})

    wire = %{wire | field_outcomes: fields}

    assert {:ok, %Reply{fields: ^fields}} =
             Reply.validate(wire, :interact_mutation, scope)

    assert {:ok, %Reply{fields: [], receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED}}} =
             Reply.validate(%{wire | field_outcomes: [base]}, :interact_mutation, scope)

    for bad <- ["", " ", "line\nbreak", "<tag>", String.duplicate("x", 257)] do
      [first, second] = fields
      invalid = %{wire | field_outcomes: [first, %{second | field_message: bad}]}

      assert {:ok, %Reply{fields: [], receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED}}} =
               Reply.validate(invalid, :interact_mutation, scope)
    end
  end

  test "does not infer a mutation from a success or error effect", %{vectors: vectors} do
    assert {:error, :invalid_receipt} =
             Reply.validate(reply(vectors, "ack"), :interact_mutation, [])

    assert {:ok,
            %Reply{
              effect: {:error_code, :ERROR_CODE_OUTCOME_UNKNOWN},
              receipt: %{status: :MUTATION_STATUS_OUTCOME_UNKNOWN}
            }} =
             Reply.validate(reply(vectors, "fetch_unknown"), :interact_mutation, [])

    assert {:ok,
            %Reply{
              effect: {:error_code, :ERROR_CODE_STALE},
              receipt: %{status: :MUTATION_STATUS_NOT_EXECUTED}
            }} =
             Reply.validate(reply(vectors, "fetch_stale"), :interact_mutation, [])
  end

  test "checks confirmation eligibility before handing the accept handle to runtime",
       %{vectors: vectors} do
    for name <- ~w(confirmation_offer confirmation_default) do
      assert {:ok, %Reply{effect: {:confirmation, _}}} =
               Reply.validate(reply(vectors, name), :interact_mutation, submit: :NO_SUBMISSION)
    end

    for {name, submit} <- [
          {"confirmation_after_submit", :FORM_VALUES},
          {"confirmation_no_handle", :NO_SUBMISSION},
          {"confirmation_applied_early", :NO_SUBMISSION}
        ] do
      assert {:ok, %Reply{effect: {:error, :invalid_effect}}} =
               Reply.validate(reply(vectors, name), :interact_mutation, submit: submit)
    end
  end

  defp reply(vectors, name) do
    assert %{payload: {:ui_reply, reply}} = Map.fetch!(vectors, name)
    reply
  end
end
