defmodule ZaqWeb.Components.DesignSystem.MultiSelect do
  @moduledoc """
  Native listbox for selecting multiple values. The empty input distinguishes
  an intentionally cleared selection from an absent or disabled field.
  """

  use Phoenix.Component

  alias ZaqWeb.Components.DesignSystem.FieldHint

  attr :id, :string, required: true
  attr :name, :string, required: true, doc: "Complete input name, including any array suffix."
  attr :label, :string, required: true
  attr :options, :list, required: true, doc: "Ordered {label, value} pairs."
  attr :selected, :list, default: []
  attr :required, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :hint, :string, default: nil
  attr :errors, :list, default: []

  def multi_select(assigns) do
    ~H"""
    <div class="zaq-field-row-block">
      <label for={@id} class="zaq-field-label-uppercase zaq-text-caption">{@label}</label>
      <input type="hidden" name={@name} value="" disabled={@disabled} />
      <select
        id={@id}
        name={@name}
        class="zaq-control-text"
        size={max(1, min(length(@options), 5))}
        multiple
        disabled={@disabled}
        required={@required}
        aria-invalid={if(@errors != [], do: "true")}
        aria-describedby={if(@hint && @errors == [], do: "#{@id}-hint")}
      >
        <option :for={{label, value} <- @options} value={value} selected={value in @selected}>
          {label}
        </option>
      </select>
      <FieldHint.field_messages errors={@errors} hint={@hint} hint_id={"#{@id}-hint"} />
    </div>
    """
  end
end
