defmodule Zaq.Engine.Extension.UI.BindingTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiBinding,
    UiRuleMessage,
    UiSelection,
    UiValue,
    UiVersionedKey
  }

  alias Zaq.Engine.Extension.UI.{Binding, Registry}
  alias Zaq.ExtensionGateway.UIVectors

  @valid_forms ~w(scalar_form bounded_form file_form protected_form)
  @invalid_forms ~w(single_choice_missing_bounds scalar_kind_mismatch single_choice_wrong_bound
    inverted_choice_bounds inverted_text_bounds inverted_numeric_bounds wrong_bound_kind
    password_missing_protection password_downgrade password_prefilled password_nonempty_initial
    protected_prefilled binding_forbidden_parameter binding_unknown_role binding_missing_kind
    binding_unknown_kind binding_zero_kind file_with_scalar_kind file_confidential_flag
    file_invalid_extension file_invalid_maximum)
  @extensions [".zaqlic"]

  setup_all do
    vectors = UIVectors.load(@valid_forms ++ @invalid_forms)
    %{vectors: vectors}
  end

  test "accepts peer bindings for each matching profile", %{vectors: vectors} do
    for form <- @valid_forms do
      version = if form == "protected_form", do: 2, else: 1
      assert results = validate_form_bindings(vectors, form, version)
      assert results != []
      assert Enum.all?(results, &match?({:ok, %Binding{}}, &1)), form
    end
  end

  test "rejects peer bindings with forbidden fields, missing kinds or bad bounds", %{
    vectors: vectors
  } do
    for form <- @invalid_forms do
      version = if form == "protected_prefilled", do: 2, else: 1

      assert Enum.any?(validate_form_bindings(vectors, form, version), &match?({:error, _}, &1)),
             form
    end
  end

  test "host protection cannot be changed by remote properties or unselected versions" do
    field = %UiBinding{
      id: "password",
      role: :BINDING_ROLE_VALUE_INPUT,
      value_kind: :UI_VALUE_KIND_STRING,
      confidential: true
    }

    text = profile("zaq.field.text", 1)
    protected_text = profile("zaq.field.text", 2)
    password = profile("zaq.field.password", 1)

    assert {:error, :invalid_binding} = Binding.validate(field, text, @extensions)

    assert {:ok, %Binding{protected?: true}} =
             Binding.validate(field, protected_text, @extensions)

    assert {:ok, %Binding{protected?: true}} = Binding.validate(field, password, @extensions)

    assert {:error, :invalid_binding} =
             Binding.validate(%{field | confidential: false}, password, @extensions)
  end

  test "public parameters accept scalar kinds and forbid supplied defaults and flags" do
    parameter = %UiBinding{
      id: "public",
      role: :BINDING_ROLE_PARAMETER,
      value_kind: :UI_VALUE_KIND_BOOLEAN,
      required: false
    }

    assert :ok = Binding.validate_parameter(parameter)

    assert {:error, :invalid_binding} =
             Binding.validate_parameter(%{parameter | confidential: false})

    assert {:error, :invalid_binding} =
             Binding.validate_parameter(%{parameter | initial: %UiValue{}})

    assert {:error, :invalid_binding} =
             Binding.validate_parameter(%{parameter | value_kind: :UI_VALUE_KIND_SELECTION})
  end

  test "an empty optional selection is typed, and a required selection must be nonempty on submit",
       %{vectors: vectors} do
    selection = %UiValue{value: {:selection, %UiSelection{}}}
    radio = Enum.find(view_nodes(vectors, "scalar_form"), &(&1.renderer_key == "zaq.field.radio"))
    profile = profile(radio.renderer_key, 1)

    assert {:ok, optional} =
             Binding.validate(%{radio.binding | required: false}, profile, @extensions)

    assert :ok = Binding.validate_value(optional, selection)

    assert {:ok, required} =
             Binding.validate(%{radio.binding | required: true}, profile, @extensions)

    assert {:error, :invalid_value} = Binding.validate_value(required, selection)
  end

  test "messages can only decorate an explicitly declared applicable constraint once" do
    profile = profile("zaq.field.number", 1)
    rule = %UiRuleMessage{rule: :MINIMUM, message: "Use at least one."}

    wire = %UiBinding{
      id: "count",
      role: :BINDING_ROLE_VALUE_INPUT,
      value_kind: :UI_VALUE_KIND_INTEGER,
      minimum: %UiValue{value: {:integer_value, 1}},
      rule_messages: [rule]
    }

    assert {:ok, binding} = Binding.validate(wire, profile, @extensions)
    assert :ok = Binding.validate_value(binding, %UiValue{value: {:integer_value, 70_000}})

    for bad <- [
          [rule, rule],
          [%{rule | rule: :MAXIMUM}],
          [%{rule | rule: :REQUIRED}],
          [%{rule | rule: 42}],
          [%{rule | message: "<tag>"}]
        ] do
      assert {:error, :invalid_binding} =
               Binding.validate(%{wire | rule_messages: bad}, profile, @extensions)
    end
  end

  property "typed integers stay within the inclusive declared bounds without string coercion" do
    profile = profile("zaq.field.number", 1)

    check all(
            first <- integer(-100..100),
            second <- integer(first..100),
            value <- integer(-110..110)
          ) do
      wire = %UiBinding{
        id: "count",
        role: :BINDING_ROLE_VALUE_INPUT,
        value_kind: :UI_VALUE_KIND_INTEGER,
        minimum: %UiValue{value: {:integer_value, first}},
        maximum: %UiValue{value: {:integer_value, second}}
      }

      assert {:ok, binding} = Binding.validate(wire, profile, @extensions)
      expected = if value in first..second, do: :ok, else: {:error, :invalid_value}
      assert expected == Binding.validate_value(binding, %UiValue{value: {:integer_value, value}})

      assert {:error, :invalid_value} =
               Binding.validate_value(binding, %UiValue{value: {:string_value, to_string(value)}})
    end
  end

  defp validate_form_bindings(vectors, name, version) do
    for node <- view_nodes(vectors, name), not is_nil(node.binding) do
      version =
        if node.renderer_key in ~w(zaq.field.text zaq.field.textarea), do: version, else: 1

      Binding.validate(node.binding, profile(node.renderer_key, version), @extensions)
    end
  end

  defp view_nodes(vectors, name) do
    assert %{payload: {:ui_reply, %{outcome: {:view, view}}}} = Map.fetch!(vectors, name)
    view.nodes
  end

  defp profile(key, version) do
    entry = %UiVersionedKey{key: key, version: version}
    assert {:ok, registry} = Registry.select([entry], [entry])
    assert {:ok, profile} = Registry.fetch(registry, key)
    profile
  end
end
