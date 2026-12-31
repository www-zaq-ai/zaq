defmodule Zaq.Engine.Extension.UI.ActionBindings do
  @moduledoc """
  Resolves a validated view's public inputs and table projections against one
  authorized provider catalog snapshot. Resolution does not dispatch Actions.
  """

  alias Zaq.Engine.Extension.{ProviderCatalog, ProviderSchema}

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiActionBindings,
    UiActionSelector,
    UiActionTable,
    UiActionTrigger,
    UiFormValues,
    UiOutcome,
    UiSelection,
    UiValue
  }

  alias Zaq.Engine.Extension.UI.{Binding, Form, Value}

  @max_bindings 16
  @max_arguments 16
  @max_columns 8
  @max_refresh 4
  @max_page_size 32
  @max_token_bytes 256
  @cell_types ~w(string boolean integer number)
  @scalar_kinds %{
    UI_VALUE_KIND_STRING: ~w(string),
    UI_VALUE_KIND_BOOLEAN: ~w(boolean),
    UI_VALUE_KIND_INTEGER: ~w(integer number),
    UI_VALUE_KIND_NUMBER: ~w(number)
  }

  @doc "Validates all bindings atomically against the supplied active snapshot."
  def validate(nil, _graph, _controls, _forms, _snapshot), do: {:ok, nil}

  def validate(
        %UiActionBindings{
          provider_catalog_revision: revision,
          triggers: triggers,
          tables: tables
        },
        graph,
        controls,
        forms,
        %ProviderCatalog{revision: revision} = catalog
      )
      when revision > 0 and (length(triggers) + length(tables)) in 1..@max_bindings do
    controls = Map.new(controls, fn {_handle, control} -> {control.node_id, control} end)

    with {:ok, tables} <- index(tables, &table(&1, graph, catalog)),
         {:ok, triggers} <- index(triggers, &trigger(&1, controls, forms, graph, catalog)),
         true <-
           Enum.all?(triggers, fn {_id, trigger} -> refresh_targets?(trigger.refresh, tables) end) do
      {:ok, %{revision: revision, tables: tables, triggers: triggers}}
    else
      _ -> {:error, :invalid_action_bindings}
    end
  end

  def validate(_wire, _graph, _controls, _forms, nil), do: {:error, :forbidden_capability}

  def validate(_wire, _graph, _controls, _forms, _snapshot),
    do: {:error, :invalid_action_bindings}

  @doc "Projects a submission already checked by the scoped form validator."
  def arguments(%{mappings: mappings, input_schema: schema}, nil) when map_size(mappings) == 0,
    do: ProviderSchema.prepare_params(schema, %{})

  def arguments(
        %{mappings: mappings, input_schema: schema},
        {:values,
         %UiFormValues{
           fields: fields,
           protected_text: []
         }}
      ) do
    args =
      Enum.reduce_while(fields, {:ok, %{}}, fn field, {:ok, args} ->
        with {:ok, property} <- Map.fetch(mappings, field.id),
             {:ok, value} <- public_value(field.value) do
          {:cont, {:ok, Map.put(args, property, value)}}
        else
          _ -> {:halt, {:error, :invalid_argument}}
        end
      end)

    with {:ok, args} <- args, do: ProviderSchema.prepare_params(schema, args)
  end

  def arguments(_trigger, _submission), do: {:error, :invalid_argument}

  @doc "Maps an entire validated issue list through one submitted trigger's public bindings."
  def field_outcomes(%{mappings: mappings}, issues) do
    by_argument = Map.new(mappings, fn {binding, argument} -> {argument, binding} end)

    fields =
      for issue <- issues, {:ok, binding} <- [Map.fetch(by_argument, issue.argument)] do
        %UiOutcome{
          domain: :OUTCOME_DOMAIN_FIELD,
          binding_id: binding,
          field_code: :FIELD_CODE_INVALID,
          field_message: issue.message
        }
      end

    if fields != [] and length(fields) == length(issues) and
         distinct?(Enum.map(fields, & &1.binding_id)),
       do: {:ok, fields},
       else: :error
  end

  @doc "Builds read arguments with the fixed host page size and an optional server-held cursor."
  def page_arguments(%{page_size: size}, nil), do: {:ok, %{"page_size" => size}}

  def page_arguments(%{page_size: size}, token) do
    if token?(token),
      do: {:ok, %{"page_size" => size, "page_token" => token}},
      else: {:error, :invalid_argument}
  end

  @doc "Returns bounded display rows and the cursor to retain in the Engine scope."
  def page(table, result) do
    with true <- ProviderSchema.valid?(table.output_schema, result),
         rows when length(rows) <= table.page_size <- Map.fetch!(result, table.rows_property),
         {:ok, cursor} <- next_token(result),
         cells <- Enum.map(rows, fn row -> Enum.map(table.columns, &Map.fetch!(row, &1)) end),
         true <- Enum.all?(cells, fn row -> Enum.all?(row, &display_value?/1) end) do
      {:ok, %{rows: cells, next_page_token: cursor}}
    else
      _ -> {:error, :invalid_result}
    end
  end

  defp index(descriptors, resolve) do
    Enum.reduce_while(descriptors, {:ok, %{}}, fn descriptor, {:ok, indexed} ->
      with {:ok, id, binding} <- resolve.(descriptor),
           false <- Map.has_key?(indexed, id) do
        {:cont, {:ok, Map.put(indexed, id, binding)}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp trigger(%UiActionTrigger{control_node_id: id} = wire, controls, forms, graph, snapshot) do
    with %{profile: %{kind: :button, version: 1}} <- graph.nodes[id],
         %{control: control} = scoped <- controls[id],
         {:ok, entry, target} <- resolve(wire.action, snapshot),
         true <- control_access?(scoped, entry.access),
         {:ok, mappings} <-
           mappings(
             control.submit,
             scoped.form_id,
             wire.arguments,
             forms,
             graph,
             entry.input_schema
           ) do
      {:ok, id,
       %{
         target: target,
         input_schema: entry.input_schema,
         mappings: mappings,
         refresh: wire.refresh_table_node_ids
       }}
    else
      _ -> :error
    end
  end

  defp control_access?(%{control: %{action: :READ}}, :read_only), do: true

  defp control_access?(%{control: %{action: :MUTATE}, read_only?: false}, :mutating), do: true

  defp control_access?(_control, _access), do: false

  defp mappings(:NO_SUBMISSION, _form_id, [], _forms, _graph, schema) do
    if ProviderSchema.valid?(schema, %{}), do: {:ok, %{}}, else: :error
  end

  defp mappings(:FORM_VALUES, form_id, arguments, forms, graph, schema)
       when length(arguments) in 1..@max_arguments do
    with %{node: %{renderer_key: "zaq.form.standard"}, profile: %{version: 1}} <-
           graph.nodes[form_id],
         %Form{submit: :FORM_VALUES, bindings: fields} <- forms[form_id],
         true <- Enum.all?(fields, fn {_id, binding} -> binding.protected? == false end),
         {:ok, mappings} <- index(arguments, &mapping(&1, fields, schema)),
         properties <- Map.values(mappings),
         true <- distinct?(properties) and Enum.all?(schema["required"], &(&1 in properties)) do
      {:ok, mappings}
    else
      _ -> :error
    end
  end

  defp mappings(_submit, _form_id, _arguments, _forms, _graph, _schema), do: :error

  defp mapping(%{binding_id: id, argument: property}, fields, schema) do
    with %Binding{wire: wire, protected?: false} <- fields[id],
         {:ok, property_schema} <- Map.fetch(schema["properties"], property),
         true <- matches_schema?(wire, property_schema) do
      {:ok, id, property}
    else
      _ -> :error
    end
  end

  defp matches_schema?(
         %{value_kind: :UI_VALUE_KIND_SELECTION, max_selected: 1, options: options},
         %{
           "type" => "string",
           "enum" => choices
         }
       ),
       do: Enum.all?(options, &(&1.id in choices))

  defp matches_schema?(%{value_kind: kind}, %{"type" => type}),
    do: type in Map.get(@scalar_kinds, kind, [])

  defp table(
         %UiActionTable{table_node_id: id, page_size: size, column_properties: columns} = wire,
         graph,
         snapshot
       )
       when size in 1..@max_page_size and length(columns) in 1..@max_columns do
    with true <- distinct?(columns),
         true <- table_layout?(graph, id, length(columns)),
         {:ok, %{access: :read_only} = entry, target} <- resolve(wire.action, snapshot),
         true <- page_schema?(entry.input_schema),
         true <- row_schema?(entry.output_schema, wire.rows_property, columns) do
      {:ok, id,
       %{
         target: target,
         output_schema: entry.output_schema,
         rows_property: wire.rows_property,
         columns: columns,
         page_size: size
       }}
    else
      _ -> :error
    end
  end

  defp table(_wire, _graph, _snapshot), do: :error

  defp table_layout?(graph, id, width) do
    with %{node: %{renderer_key: "zaq.table.native"} = node, profile: %{version: 1}} <-
           graph.nodes[id],
         [header] <- children(node, "header"),
         %{node: row} <- graph.nodes[header] do
      children(node, "body") == [] and children(node, "footer") in [[], nil] and
        length(children(row, "cells")) == width
    else
      _ -> false
    end
  end

  defp children(node, region),
    do: Enum.find_value(node.regions, fn item -> if item.name == region, do: item.child_ids end)

  defp page_schema?(%{"properties" => properties, "required" => required}) do
    match?(%{"type" => "integer"}, properties["page_size"]) and
      match?(%{"type" => "string"}, properties["page_token"]) and
      required -- ["page_size"] == []
  end

  defp row_schema?(%{"properties" => properties, "required" => required}, rows, columns) do
    with true <- rows != "next_page_token" and rows in required,
         %{
           "type" => "array",
           "items" => %{"type" => "object", "properties" => cells, "required" => required_cells}
         } <-
           properties[rows],
         true <- optional_token_schema?(properties, required) do
      Enum.all?(columns, fn column ->
        column in required_cells and get_in(cells, [column, "type"]) in @cell_types
      end)
    else
      _ -> false
    end
  end

  defp optional_token_schema?(properties, required) do
    "next_page_token" not in required and
      (not Map.has_key?(properties, "next_page_token") or
         match?(%{"type" => "string"}, properties["next_page_token"]))
  end

  defp resolve(%UiActionSelector{key: key, version: version}, catalog) do
    with {:ok, %{version: ^version, access: access} = entry}
         when access in [:read_only, :mutating] <-
           Map.fetch(catalog.entries, key) do
      {:ok, entry,
       %{
         key: key,
         version: version,
         contract: ProviderCatalog.contract(entry),
         catalog_revision: catalog.revision,
         access: access
       }}
    end
  end

  defp resolve(_selector, _snapshot), do: :error

  defp refresh_targets?(targets, tables),
    do:
      length(targets) <= @max_refresh and distinct?(targets) and
        Enum.all?(targets, &Map.has_key?(tables, &1))

  defp distinct?(values), do: MapSet.size(MapSet.new(values)) == length(values)

  defp public_value(%UiValue{value: {:selection, %UiSelection{option_ids: [id]}}}), do: {:ok, id}

  defp public_value(value) do
    with {:ok, {kind, scalar}} when is_map_key(@scalar_kinds, kind) <- Value.scalar(value),
         do: {:ok, scalar}
  end

  defp next_token(result) do
    case Map.fetch(result, "next_page_token") do
      :error -> {:ok, nil}
      {:ok, token} -> if token?(token), do: {:ok, token}, else: :error
    end
  end

  defp token?(token) when is_binary(token) and byte_size(token) in 1..@max_token_bytes,
    do: String.valid?(token)

  defp token?(_token), do: false

  defp display_value?(value) when is_binary(value), do: Value.text?(value)
  defp display_value?(value), do: is_boolean(value) or is_number(value)
end
