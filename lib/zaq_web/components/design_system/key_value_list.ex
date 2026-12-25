defmodule ZaqWeb.Components.DesignSystem.KeyValueList do
  @moduledoc """
  Definition lists for inline fields, stacked details, and justified values.
  The caller provides display-ready values, including any code or time formatting.
  """

  use Phoenix.Component

  attr :id, :string, required: true
  attr :variant, :atom, values: [:inline, :stacked, :justified], default: :inline

  slot :entry, required: true do
    attr :label, :string, required: true
  end

  def key_value_list(assigns) do
    ~H"""
    <dl id={@id} class={list_class(@variant)}>
      <div :for={entry <- @entry} class={entry_class(@variant)}>
        <dt class={if(@variant == :stacked, do: "zaq-text-caption", else: "zaq-text-body-sm")}>
          {entry.label}
        </dt>
        <dd class="min-w-0 break-all">{render_slot(entry)}</dd>
      </div>
    </dl>
    """
  end

  defp list_class(:stacked), do: "space-y-2 zaq-text-body-sm"
  defp list_class(:inline), do: "zaq-layout-stack-tight"
  defp list_class(:justified), do: "zaq-text-body-sm"

  defp entry_class(:inline), do: "zaq-layout-inline flex-wrap break-all"
  defp entry_class(:stacked), do: "space-y-2 break-all"
  defp entry_class(:justified), do: "flex flex-wrap justify-between gap-x-3 break-all"
end
