defmodule ZaqWeb.Components.DesignSystem.ConditionEditorTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Phoenix.LiveViewTest

  alias Zaq.Agent.Tools.Workflow.Condition
  alias ZaqWeb.Components.DesignSystem.ConditionEditor

  @empty %{"match" => "all", "conditions" => []}
  @account_fields %{
    "active" => %{label: "Active", type: :boolean, operators: ["eq"]},
    "labels" => %{label: "Labels", type: :string_list, operators: ~w(contains empty)}
  }
  @invoice_fields %{
    "amount" => %{label: "Amount", type: :number, operators: ~w(gte lt)},
    "currency" => %{label: "Currency", type: {:enum, ["EUR", "USD"]}, operators: ~w(eq in)}
  }

  property "typed values survive edits and are evaluated by Condition" do
    check all(amount <- integer(1..10_000), active <- boolean()) do
      invoice =
        @empty
        |> ConditionEditor.change(:group, "root", @invoice_fields)
        |> ConditionEditor.update_control("root-0", "match", "any", @invoice_fields)
        |> ConditionEditor.update_control("root-0-0", "value", to_string(amount), @invoice_fields)
        |> ConditionEditor.change(:add, "root-0", @invoice_fields)
        |> ConditionEditor.update_control("root-0-1", "key", "currency", @invoice_fields)
        |> ConditionEditor.update_control("root-0-1", "op", "in", @invoice_fields)
        |> ConditionEditor.update_control("root-0-1", "value", "EUR, USD", @invoice_fields)

      assert ConditionEditor.complete?(invoice)
      assert :ok = Condition.validate(%{"params" => invoice})
      assert {:ok, %{passed: true}} = evaluate(invoice, %{"amount" => amount})
      assert {:ok, %{passed: true}} = evaluate(invoice, %{"amount" => 0, "currency" => "USD"})
      assert {:ok, %{passed: false}} = evaluate(invoice, %{"amount" => 0, "currency" => "GBP"})

      account =
        @empty
        |> ConditionEditor.change(:add, "root", @account_fields)
        |> ConditionEditor.update_control("root-0", "value", to_string(active), @account_fields)

      assert {:ok, %{passed: true}} = evaluate(account, %{"active" => active})
      assert {:ok, %{passed: false}} = evaluate(account, %{"active" => not active})
    end
  end

  test "retains untouched metadata and rejects controls outside the catalog and tree" do
    active = %{"key" => "active", "value" => false, "default" => false}
    labels = %{"key" => "labels", "op" => "empty", "default" => nil}
    original = %{"match" => "all", "conditions" => [active, labels]}

    assert ConditionEditor.update_control(original, "root-0", "op", "contains", @account_fields) ==
             original

    assert ConditionEditor.update_control(original, "root-0", "key", "amount", @account_fields) ==
             original

    assert ConditionEditor.change(original, :remove, "root-0-0", @account_fields) == original
    updated = ConditionEditor.update_control(original, "root-0", "value", "true", @account_fields)
    assert updated["conditions"] == [%{active | "value" => true}, labels]
    refute Map.has_key?(List.last(updated["conditions"]), "value")
  end

  test "an empty inner group renders a local error" do
    group =
      @empty
      |> ConditionEditor.change(:group, "root", @account_fields)
      |> ConditionEditor.change(:remove, "root-0-0", @account_fields)

    refute ConditionEditor.complete?(group)
    assert {:error, _} = Condition.validate(%{"params" => group})

    html =
      render_component(&ConditionEditor.editor/1,
        id: "condition",
        group: group,
        fields: @account_fields,
        target: nil,
        show_errors: true
      )

    assert html =~ ~s(id="condition-root-0-group")
    assert html =~ "This group needs at least one condition."
  end

  test "list operators preserve compatible operands when switching between controls" do
    fields = %{"labels" => %{type: :string_list, operators: ~w(contains eq neq empty)}}
    tree = %{"conditions" => [%{"key" => "labels", "op" => "contains", "value" => "audio"}]}

    equal = ConditionEditor.update_control(tree, "root-0", "op", "eq", fields)
    assert [%{"op" => "eq", "value" => ["audio"]}] = equal["conditions"]

    unequal = ConditionEditor.update_control(equal, "root-0", "op", "neq", fields)
    assert [%{"op" => "neq", "value" => ["audio"]}] = unequal["conditions"]

    contains = ConditionEditor.update_control(unequal, "root-0", "op", "contains", fields)
    assert [%{"op" => "contains", "value" => value}] = contains["conditions"]
    assert is_binary(value)
  end

  defp evaluate(params, facts) do
    params
    |> Map.put(:input, facts)
    |> Map.put(:on_fail, :continue)
    |> Condition.run(%{})
  end
end
