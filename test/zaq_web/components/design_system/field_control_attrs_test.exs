defmodule ZaqWeb.Components.DesignSystem.FieldControlAttrsTest do
  use ExUnit.Case, async: true
  use Phoenix.Component

  import Phoenix.LiveViewTest

  alias ZaqWeb.Components.DesignSystem.FieldHint

  use ZaqWeb.Components.DesignSystem.FieldControlAttrs

  def hint_preview(assigns) do
    ~H"""
    <FieldHint.field_messages
      hint={@hint}
      hint_tone={@hint_tone}
      hint_id={@hint_id}
    />
    """
  end

  test "omitted hint is optional" do
    document =
      render_component(&hint_preview/1, %{})
      |> LazyHTML.from_fragment()

    assert Enum.empty?(LazyHTML.query(document, ".zaq-field-hint"))
  end

  test "hint defaults to informational tone without an id" do
    document =
      render_component(&hint_preview/1, %{hint: "Shown below the control"})
      |> LazyHTML.from_fragment()

    hint = LazyHTML.query(document, "p.zaq-field-hint.zaq-field-hint--info")
    assert Enum.count(hint) == 1
    assert String.trim(LazyHTML.text(hint)) == "Shown below the control"
    assert LazyHTML.attribute(hint, "id") == []
  end

  test "explicit hint tone and id override the defaults" do
    document =
      render_component(&hint_preview/1, %{
        hint: "Ready to save",
        hint_tone: :success,
        hint_id: "save-hint"
      })
      |> LazyHTML.from_fragment()

    hint = LazyHTML.query(document, "p#save-hint.zaq-field-hint.zaq-field-hint--success")
    assert Enum.count(hint) == 1
    assert String.trim(LazyHTML.text(hint)) == "Ready to save"
  end
end
