defmodule ZaqWeb.Components.DesignSystem.RadioGroup do
  @moduledoc "Single-choice form control using native radios in plain or segmented presentation."

  use Phoenix.Component

  alias ZaqWeb.Components.DesignSystem.FieldHint

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :options, :list, required: true, doc: "Ordered {label, value} pairs."
  attr :selected, :string, default: nil
  attr :variant, :atom, values: [:standard, :segmented], default: :standard
  attr :required, :boolean, default: false
  attr :disabled, :boolean, default: false
  attr :hint, :string, default: nil
  attr :errors, :list, default: []

  def radio_group(assigns) do
    assigns = assign(assigns, :segmented?, assigns.variant == :segmented)

    ~H"""
    <fieldset
      id={@id}
      disabled={@disabled}
      aria-describedby={if(@hint && @errors == [], do: "#{@id}-hint")}
    >
      <legend class="zaq-text-body-sm">{@label}</legend>
      <div class={if(@segmented?, do: "zaq-toggle-group flex-wrap", else: "zaq-layout-stack-tight")}>
        <label
          :for={{label, value} <- @options}
          class={
            if(@segmented?,
              do: "zaq-toggle-segment zaq-toggle-segment--text-only zaq-text-body-sm",
              else: "zaq-checkbox-label zaq-text-body-sm"
            )
          }
        >
          <input
            type="radio"
            class={if(@segmented?, do: "sr-only")}
            name={@name}
            value={value}
            checked={value == @selected}
            required={@required}
            aria-invalid={if(@errors != [], do: "true")}
          />
          {label}
        </label>
      </div>
      <FieldHint.field_messages errors={@errors} hint={@hint} hint_id={"#{@id}-hint"} />
    </fieldset>
    """
  end
end
