defmodule Zaq.Engine.Extension.UI.FormTest do
  use ExUnit.Case, async: true

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiFormValues, UiVersionedKey}
  alias Zaq.Engine.Extension.UI.{Binding, Form, Registry}
  alias Zaq.ExtensionGateway.UIVectors

  @ordinary %{
    "form_subset_omits_optional" => :ok,
    "form_missing_required" => {:error, :missing_required_binding},
    "protected_for_public" => {:error, :invalid_payload},
    "duplicate_field" => {:error, :duplicate_binding},
    "file_on_scalar_submit" => {:error, :wrong_submission_kind},
    "values_absent" => {:error, :wrong_submission_kind},
    "password_empty" => :ok,
    "password_utf8" => :ok,
    "password_in_fields" => {:error, :invalid_payload},
    "protected_absent_data" => {:error, :invalid_payload},
    "protected_invalid_utf8" => {:error, :invalid_payload},
    "protected_binary_kind" => {:error, :invalid_payload},
    "protected_unknown_kind" => {:error, :invalid_payload},
    "protected_zero_kind" => {:error, :invalid_payload},
    "duplicate_protected" => {:error, :duplicate_binding},
    "mixed_binding" => {:error, :duplicate_binding}
  }
  @file_cases %{
    "file_absent_data" => {:error, :invalid_payload},
    "file_empty" => {:error, :invalid_payload},
    "file_one" => :ok,
    "file_limit" => :ok,
    "file_over_limit" => {:error, :too_large},
    "file_as_text" => {:error, :invalid_payload},
    "file_no_submission" => {:error, :wrong_submission_kind},
    "file_wrong_id" => {:error, :invalid_payload},
    "scalar_on_file_submit" => {:error, :wrong_submission_kind}
  }

  setup_all do
    names =
      Map.keys(@ordinary) ++
        Map.keys(@file_cases) ++
        ~w(scalar_form bounded_form protected_form file_form file_smaller_cap file_exceeds_declared
          values_present_empty stronger_utf8 bound_inclusive bound_exceeded protected_over_bound)

    %{vectors: UIVectors.load(names)}
  end

  test "validates the ordinary and protected channels before applying them to a form", %{
    vectors: vectors
  } do
    form = form(vectors, "scalar_form")

    for {name, expected} <- @ordinary do
      assert Form.validate_submission(:FORM_VALUES, form, submission(vectors, name)) == expected,
             name
    end
  end

  test "honors inclusive declared bounds, exact protected bytes and a present empty values arm",
       %{
         vectors: vectors
       } do
    bounded = form(vectors, "bounded_form")
    protected = form(vectors, "protected_form", 2)
    assert {:ok, empty} = Form.build([])

    for {form, name, expected} <- [
          {bounded, "bound_inclusive", :ok},
          {bounded, "bound_exceeded", {:error, :invalid_value}},
          {bounded, "protected_over_bound", {:error, :invalid_value}},
          {protected, "stronger_utf8", :ok},
          {empty, "values_present_empty", :ok}
        ] do
      assert Form.validate_submission(:FORM_VALUES, form, submission(vectors, name)) == expected,
             name
    end

    assert :ok = Form.validate_submission(:NO_SUBMISSION, nil, nil)

    assert {:error, :wrong_submission_kind} =
             Form.validate_submission(:NO_SUBMISSION, nil, {:values, %UiFormValues{}})
  end

  test "file forms require one bound opaque nonempty file within both byte ceilings", %{
    vectors: vectors
  } do
    form = form(vectors, "file_form")

    for {name, expected} <- @file_cases do
      assert Form.validate_submission(:FORM_FILE, form, submission(vectors, name)) == expected,
             name
    end

    smaller = form(vectors, "file_smaller_cap")

    assert {:error, :too_large} =
             Form.validate_submission(
               :FORM_FILE,
               smaller,
               submission(vectors, "file_exceeds_declared")
             )

    assert {:error, :invalid_form} =
             Form.build(bindings(vectors, "file_form", 1) ++ bindings(vectors, "scalar_form", 1))
  end

  test "caps distinct bindings to their form before looking at submissions", %{vectors: vectors} do
    [binding | _others] = bindings(vectors, "scalar_form", 1)

    fields =
      for id <- 1..32 do
        %{binding | wire: %{binding.wire | id: "field-#{id}"}}
      end

    assert {:ok, %{bindings: indexed}} = Form.build(fields)
    assert map_size(indexed) == 32
    assert {:error, :invalid_form} = Form.build([binding | fields])
    assert {:error, :invalid_form} = Form.build([binding, binding])
  end

  defp form(vectors, name, version \\ 1) do
    assert {:ok, form} = Form.build(bindings(vectors, name, version))
    form
  end

  defp bindings(vectors, name, version) do
    assert %{payload: {:ui_reply, %{outcome: {:view, view}}}} = Map.fetch!(vectors, name)

    for node <- view.nodes, not is_nil(node.binding) do
      version =
        if node.renderer_key in ~w(zaq.field.text zaq.field.textarea), do: version, else: 1

      pair = %UiVersionedKey{key: node.renderer_key, version: version}
      assert {:ok, registry} = Registry.select([pair], [pair])
      assert {:ok, profile} = Registry.fetch(registry, pair.key)
      assert {:ok, binding} = Binding.validate(node.binding, profile, [".zaqlic"])
      binding
    end
  end

  defp submission(vectors, name) do
    assert %{payload: {:ui_request, %{operation: {:interact, interaction}}}} =
             Map.fetch!(vectors, name)

    interaction.submission
  end
end
