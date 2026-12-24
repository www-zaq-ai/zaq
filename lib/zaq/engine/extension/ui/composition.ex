defmodule Zaq.Engine.Extension.UI.Composition do
  @moduledoc false

  alias Zaq.Engine.Extension.UI.{Value, ViewGraph}

  @plain_headings ~w(zaq.display.text zaq.display.heading)
  @key_value_renderers ~w(zaq.display.text zaq.display.badge)

  @doc "Checks a node's placement and inherited read-only ceiling."
  @spec validate(ViewGraph.entry(), ViewGraph.t(), map()) :: :ok | {:error, atom()}
  def validate(entry, graph, context) do
    with :ok <- validate_ceiling(entry, context.read_only?),
         true <- allowed_in_region?(entry, context.region),
         true <- valid_children?(entry, graph) do
      :ok
    else
      false -> {:error, :invalid_composition}
      {:error, _reason} = error -> error
    end
  end

  @doc "Carries layout restrictions into children and marks native table descendants read-only."
  @spec child_context(ViewGraph.entry(), String.t(), map()) :: map()
  def child_context(entry, name, context) do
    case {entry.profile.kind, name} do
      {:table, "header"} -> %{context | region: :table_header_row, read_only?: true}
      {:table, "body"} -> %{context | region: :table_body_row, read_only?: true}
      {:table, "footer"} -> %{context | region: :table_footer, read_only?: true}
      {:table_row, _cells} -> %{context | region: table_cell_region(context.region)}
      {:pagination, _body} -> %{context | region: :pagination}
      {:key_value, _body} -> %{context | region: :key_value}
      {:accordion, "header"} -> %{context | region: :accordion_header}
      _ordinary_region -> context
    end
  end

  defp table_cell_region(:table_header_row), do: :table_header_cell
  defp table_cell_region(:table_body_row), do: :table_body_cell

  defp validate_ceiling(%{profile: %{kind: kind}}, true) when kind in [:field, :form],
    do: {:error, :read_only_violation}

  defp validate_ceiling(%{node: %{control: %{action: :MUTATE}}}, true),
    do: {:error, :read_only_violation}

  defp validate_ceiling(%{node: %{control: %{submit: submit}}}, true)
       when submit in [:FORM_VALUES, :FORM_FILE],
       do: {:error, :read_only_violation}

  defp validate_ceiling(_entry, _read_only?), do: :ok

  defp allowed_in_region?(entry, :general), do: entry.profile.kind != :table_row

  defp allowed_in_region?(entry, region) when region in [:table_header_row, :table_body_row],
    do: entry.profile.kind == :table_row

  defp allowed_in_region?(entry, :table_header_cell) do
    entry.node.renderer_key in @plain_headings and
      match?(%{text: text, value: nil} when is_binary(text), entry.node.content)
  end

  defp allowed_in_region?(entry, :table_body_cell),
    do: entry.profile.kind in [:display, :link, :button, :stack, :row]

  defp allowed_in_region?(entry, :table_footer),
    do: entry.profile.kind in [:display, :link, :button, :pagination]

  defp allowed_in_region?(entry, :pagination),
    do:
      read_button?(entry) or
        (entry.node.renderer_key == "zaq.display.text" and
           match?(%{text: text, value: nil} when is_binary(text), entry.node.content))

  defp allowed_in_region?(entry, :key_value) do
    with true <- entry.node.renderer_key in @key_value_renderers,
         %{label: label, value: value} <- entry.node.content do
      Value.label?(label) and match?({:ok, _}, Value.scalar(value))
    else
      _invalid_child -> false
    end
  end

  defp allowed_in_region?(entry, :accordion_header),
    do: entry.node.renderer_key == "zaq.display.heading"

  defp valid_children?(%{profile: %{kind: :table}, node: node}, %{nodes: nodes}) do
    [header] = children(node, "header")
    columns = length(children(nodes[header].node, "cells"))

    columns > 0 and
      Enum.all?(children(node, "body"), &(length(children(nodes[&1].node, "cells")) == columns))
  end

  defp valid_children?(%{profile: %{kind: :pagination}, node: node}, %{nodes: nodes}) do
    entries = Enum.map(children(node, "body"), &Map.fetch!(nodes, &1))

    Enum.any?(entries, &read_button?/1) and
      Enum.count(entries, &(&1.node.renderer_key == "zaq.display.text")) <= 1
  end

  defp valid_children?(_entry, _graph), do: true

  defp read_button?(%{
         profile: %{kind: :button},
         node: %{control: %{action: :READ, submit: :NO_SUBMISSION}}
       }),
       do: true

  defp read_button?(_entry), do: false

  defp children(node, region) do
    case Enum.find(node.regions, &(&1.name == region)) do
      nil -> []
      entry -> entry.child_ids
    end
  end
end
