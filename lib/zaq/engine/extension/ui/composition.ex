defmodule Zaq.Engine.Extension.UI.Composition do
  @moduledoc false

  alias Zaq.Engine.Extension.UI.{Value, ViewGraph}

  @plain_headings ~w(zaq.display.text zaq.display.heading)
  @key_value_renderers ~w(zaq.display.text zaq.display.badge)
  @row_buttons ~w(zaq.button.read-select zaq.button.read-selected)
  @panel_display ~w(zaq.display.text zaq.display.heading zaq.display.badge zaq.display.notice
    zaq.display.icon zaq.display.divider zaq.display.heading-secondary zaq.display.heading-minor
    zaq.display.datetime-seconds)

  @child_regions %{
    {:table, "header"} => {:table_header_row, :read_only},
    {:table, "body"} => {:table_body_row, :read_only},
    {:table, "footer"} => {:table_footer, :read_only},
    {:compact_table, "header"} => {:table_header_row, :read_only},
    {:compact_table, "body"} => {:compact_row, :read_only},
    {:compact_table, "footer"} => {:page_footer, :read_only},
    {:compact_table, "empty"} => {:plain_text, :read_only},
    {:pagination, "body"} => :pagination,
    {:key_value, "body"} => :key_value,
    {:accordion, "header"} => :accordion_header,
    {:master_detail, "master"} => :master_panel,
    {:master_detail, "detail"} => {:detail_panel, :read_only},
    {:master_detail, "detail-first"} => {:detail_panel, :read_only},
    {:summary, "metrics"} => {:metric, :read_only},
    {:summary, "identifier"} => {:plain_text, :read_only},
    {:upsell, "body"} => {:plain_text, :read_only},
    {:receipted, "results"} => {:result_ref, :read_only}
  }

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
  @spec child_context(ViewGraph.entry(), String.t(), non_neg_integer(), map()) :: map()
  def child_context(%{node: %{renderer_key: "zaq.display.notice"}}, name, _index, context) do
    region = if name == "actions", do: :notice_action, else: :notice_body
    %{context | region: region, read_only?: true}
  end

  def child_context(%{profile: %{kind: :table_row}}, "cells", _index, context),
    do: %{context | region: table_cell_region(context.region)}

  def child_context(%{profile: %{kind: :muted_card}}, "header", index, context),
    do: %{context | region: panel_header(context, index)}

  def child_context(%{profile: %{kind: :muted_card}}, "body", _index, context),
    do: %{context | region: panel_body(context)}

  def child_context(%{profile: %{kind: :muted_card}}, "footer", _index, context),
    do: %{
      context
      | region: if(context.region == :detail_panel, do: :forbidden, else: :page_footer)
    }

  def child_context(%{profile: %{kind: :stacked_values}}, name, _index, context),
    do: %{context | region: {:stacked_value, name}}

  def child_context(%{node: %{renderer_key: "zaq.form.inline-file"}}, "body", index, context),
    do: %{context | region: if(index == 0, do: :file_picker, else: :file_submit)}

  def child_context(%{profile: %{kind: kind}}, name, _index, context) do
    case Map.fetch(@child_regions, {kind, name}) do
      {:ok, {region, :read_only}} -> %{context | region: region, read_only?: true}
      {:ok, region} -> %{context | region: region}
      :error -> context
    end
  end

  defp panel_header(_context, 0), do: :panel_heading
  defp panel_header(%{region: :master_panel, read_only?: false}, 1), do: :master_action
  defp panel_header(_context, _index), do: :forbidden

  defp panel_body(%{region: :master_panel}), do: :master_body
  defp panel_body(_context), do: :panel_body

  defp table_cell_region(:table_header_row), do: :table_header_cell
  defp table_cell_region(:table_body_row), do: :table_body_cell
  defp table_cell_region(:compact_row), do: :compact_cell

  defp validate_ceiling(%{profile: %{kind: kind}}, true)
       when kind in [:field, :file_picker, :form],
       do: {:error, :read_only_violation}

  defp validate_ceiling(%{node: %{control: %{action: :MUTATE}}}, true),
    do: {:error, :read_only_violation}

  defp validate_ceiling(%{node: %{control: %{submit: submit}}}, true)
       when submit in [:FORM_VALUES, :FORM_FILE],
       do: {:error, :read_only_violation}

  defp validate_ceiling(_entry, _read_only?), do: :ok

  defp allowed_in_region?(entry, :general),
    do:
      entry.profile.kind not in [
        :table_row,
        :row_button,
        :inert_button,
        :metric,
        :result_ref,
        :file_picker,
        :host_link,
        :host_value
      ]

  defp allowed_in_region?(entry, region)
       when region in [:table_header_row, :table_body_row, :compact_row],
       do: entry.profile.kind == :table_row

  defp allowed_in_region?(entry, :table_header_cell) do
    entry.node.renderer_key in @plain_headings and
      match?(%{text: text, value: nil} when is_binary(text), entry.node.content)
  end

  defp allowed_in_region?(entry, :table_body_cell),
    do: entry.profile.kind in [:link, :button, :stack, :row] or ordinary_display?(entry)

  defp allowed_in_region?(entry, :table_footer),
    do: entry.profile.kind in [:link, :button, :pagination] or ordinary_display?(entry)

  defp allowed_in_region?(entry, :compact_cell),
    do:
      entry.profile.kind in [:link, :button, :stack, :row, :row_button] or
        ordinary_display?(entry) or entry.node.renderer_key == "zaq.display.datetime-seconds"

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

  defp allowed_in_region?(entry, region) when region in [:master_panel, :detail_panel],
    do: entry.profile.kind == :muted_card

  defp allowed_in_region?(entry, :panel_heading),
    do:
      entry.node.renderer_key == "zaq.display.heading" and
        match?(%{text: text} when is_binary(text), entry.node.content) and
        Value.plain?(entry.node.content.text)

  defp allowed_in_region?(entry, :master_action),
    do: entry.profile.kind == :inert_button or secondary_submit?(entry, :NO_SUBMISSION)

  defp allowed_in_region?(entry, region) when region in [:master_body, :panel_body],
    do:
      entry.node.renderer_key in @panel_display or
        entry.profile.kind in [:stack, :row, :grid, :section, :key_value, :stacked_values] or
        (region == :master_body and entry.profile.kind == :compact_table)

  defp allowed_in_region?(entry, :page_footer), do: entry.profile.kind == :pagination

  defp allowed_in_region?(entry, {:stacked_value, name}) do
    with %{label: label, value: value} <- entry.node.content,
         true <- Value.plain?(label),
         {:ok, _scalar} <- Value.scalar(value) do
      entry.node.renderer_key == "zaq.display.text" or
        (name == "body" and entry.node.renderer_key == "zaq.display.datetime-seconds")
    else
      _invalid_child -> false
    end
  end

  defp allowed_in_region?(entry, :plain_text),
    do:
      entry.node.renderer_key == "zaq.display.text" and
        match?(%{label: nil, value: nil}, entry.node.content) and
        Value.plain?(entry.node.content.text)

  defp allowed_in_region?(entry, :file_picker), do: entry.profile.kind == :file_picker
  defp allowed_in_region?(entry, :file_submit), do: secondary_submit?(entry, :FORM_FILE)
  defp allowed_in_region?(entry, :metric), do: entry.profile.kind == :metric
  defp allowed_in_region?(entry, :result_ref), do: entry.profile.kind == :result_ref
  defp allowed_in_region?(entry, :notice_action), do: entry.profile.kind == :host_link

  defp allowed_in_region?(entry, :notice_body) do
    case entry.node do
      %{renderer_key: "zaq.display.text", content: %{text: text, label: nil, value: nil}} ->
        is_binary(text)

      _other ->
        entry.profile.kind in [:host_link, :host_value]
    end
  end

  defp allowed_in_region?(_entry, :forbidden), do: false

  defp ordinary_display?(entry),
    do:
      entry.profile.kind == :display and
        Map.get(entry.profile, :content) not in [:plain_text, :datetime_seconds]

  defp secondary_submit?(entry, mode),
    do:
      entry.node.renderer_key == "zaq.button.secondary" and
        match?(%{action: :MUTATE, submit: ^mode}, entry.node.control) and
        match?(%{label: label} when is_binary(label), entry.node.content) and
        Value.plain?(entry.node.content.label)

  defp valid_children?(%{profile: %{kind: kind}, node: node}, %{nodes: nodes})
       when kind in [:table, :compact_table] do
    [header] = children(node, "header")
    columns = length(children(nodes[header].node, "cells"))
    rows = children(node, "body")

    columns > 0 and
      Enum.all?(rows, &(length(children(nodes[&1].node, "cells")) == columns)) and
      (kind == :table or valid_compact_rows?(node, rows, nodes))
  end

  defp valid_children?(%{profile: %{kind: :pagination}, node: node}, %{nodes: nodes}) do
    entries = Enum.map(children(node, "body"), &Map.fetch!(nodes, &1))

    Enum.any?(entries, &read_button?/1) and
      Enum.count(entries, &(&1.node.renderer_key == "zaq.display.text")) <= 1
  end

  defp valid_children?(%{profile: %{kind: :master_detail}, node: node}, _graph),
    do: length(node.regions) <= 2

  defp valid_children?(%{profile: %{kind: :stacked_values}, node: node}, _graph),
    do: length(node.regions) == 1

  defp valid_children?(%{node: %{renderer_key: "zaq.display.notice"} = node}, _graph) do
    has_text? = not is_nil(node.content && node.content.text)
    has_body? = children(node, "body") != []
    has_text? != has_body?
  end

  defp valid_children?(%{profile: %{kind: :receipted}, node: node}, graph),
    do: node.node_id == graph.root_id

  defp valid_children?(_entry, _graph), do: true

  defp valid_compact_rows?(node, rows, nodes) do
    selections = Enum.map(rows, &row_selections(nodes[&1].node, nodes))

    (rows == [] or children(node, "empty") == []) and
      Enum.all?(selections, &(length(&1) <= 1)) and
      Enum.count(List.flatten(selections), &(&1 == "zaq.button.read-selected")) <= 1
  end

  defp row_selections(%{renderer_key: renderer}, _nodes) when renderer in @row_buttons,
    do: [renderer]

  defp row_selections(node, nodes) do
    for region <- node.regions,
        id <- region.child_ids,
        selection <- row_selections(nodes[id].node, nodes),
        do: selection
  end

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
