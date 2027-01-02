defmodule ZaqWeb.Components.DesignSystem.OutcomeList do
  @moduledoc "Ordered operation outcomes with a visible identifier and status badge for each item."

  use Phoenix.Component

  alias ZaqWeb.Components.DesignSystem.Table

  attr :id, :string, required: true

  attr :outcomes, :list,
    required: true,
    doc: "Display-ready items with an identifier, status text, and table badge tone."

  def outcome_list(assigns) do
    ~H"""
    <ul :if={@outcomes != []} id={@id} aria-live="polite" class="space-y-2 zaq-text-body-sm">
      <li :for={outcome <- @outcomes} class="flex flex-wrap items-center gap-2">
        <span class="break-all">{outcome.identifier}</span>
        <Table.table_badge status={outcome.status} tone={outcome.tone} />
      </li>
    </ul>
    """
  end
end
