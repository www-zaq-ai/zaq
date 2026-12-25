defmodule ZaqWeb.Components.DesignSystem.ChoiceFieldsTest do
  use ZaqWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias ZaqWeb.Components.DesignSystem.{MultiSelect, RadioGroup}

  @options [{"In stock", "available"}, {"Low stock", "low"}]

  test "plain and segmented radio groups retain native labels, states and option values" do
    for variant <- [:standard, :segmented] do
      dom =
        render_component(&RadioGroup.radio_group/1,
          id: "stock",
          name: "stock",
          label: "Stock level",
          variant: variant,
          options: @options,
          selected: "low",
          required: true,
          hint: "Pick one",
          disabled: true
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.text(LazyHTML.query(dom, "legend")) == "Stock level"
      assert Enum.count(LazyHTML.query(dom, "#stock[disabled][aria-describedby=stock-hint]")) == 1

      assert Enum.count(
               LazyHTML.query(
                 dom,
                 "label input[type=radio][name=stock][value=low][checked][required]"
               )
             ) == 1

      assert Enum.count(LazyHTML.query(dom, "input[type=radio]")) == 2

      assert Enum.count(LazyHTML.query(dom, ".zaq-toggle-segment input")) ==
               if(variant == :segmented, do: 2, else: 0)
    end
  end

  test "multi-select keeps the explicit empty submission input and stable option IDs" do
    for disabled <- [false, true] do
      dom =
        render_component(&MultiSelect.multi_select/1,
          id: "stocks",
          name: "stocks[]",
          label: "Stock levels",
          options: @options,
          selected: ["available"],
          disabled: disabled,
          errors: ["Choose a stock level."]
        )
        |> LazyHTML.from_fragment()

      assert LazyHTML.text(LazyHTML.query(dom, "label[for=stocks]")) == "Stock levels"

      assert Enum.count(LazyHTML.query(dom, ~s(input[type=hidden][name="stocks[]"][value=""]))) ==
               1

      assert Enum.count(
               LazyHTML.query(
                 dom,
                 "#stocks[multiple][aria-invalid=true] option[value=available][selected]"
               )
             ) == 1

      assert Enum.count(LazyHTML.query(dom, "input[disabled], select[disabled]")) ==
               if(disabled, do: 2, else: 0)

      assert LazyHTML.text(LazyHTML.query(dom, ".zaq-field-error")) =~ "Choose a stock level."
    end
  end
end
