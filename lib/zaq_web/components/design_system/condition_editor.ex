defmodule ZaqWeb.Components.DesignSystem.ConditionEditor do
  @moduledoc """
  Edits nested Condition parameters against a caller-supplied field catalog.

  The caller owns draft state, the enclosing form, and persistence. Comparison
  controls use `condition[path][field]` names; structural events carry a path.
  """

  use Phoenix.Component

  alias ZaqWeb.Components.DesignSystem.{Button, Input}
  alias ZaqWeb.Components.SearchableSelect
  alias ZaqWeb.Select

  @operator_labels %{
    "eq" => "Equals",
    "neq" => "Does not equal",
    "contains" => "Contains",
    "empty" => "Is empty",
    "not_empty" => "Is not empty",
    "in" => "Is one of",
    "gt" => "Greater than",
    "gte" => "At least",
    "lt" => "Less than",
    "lte" => "At most"
  }

  attr :id, :string, required: true
  attr :group, :map, required: true
  attr :fields, :map, required: true
  attr :target, :any, required: true
  attr :path, :list, default: []
  attr :show_errors, :boolean, default: false

  def editor(assigns) do
    ~H"""
    <fieldset id={control_id(@id, @path, "group")} class="zaq-card-default space-y-3 p-3">
      <legend class="zaq-text-h4">Condition group</legend>
      <Select.select
        id={control_id(@id, @path, "match")}
        name={name(@path, "match")}
        label="Match"
        value={Map.get(@group, "match", "all")}
        options={[{"All conditions (AND)", "all"}, {"Any condition (OR)", "any"}]}
      />
      <p :if={children(@group) == []} class="zaq-field-helper">
        Add a comparison or a group to define when this rule matches.
      </p>
      <p :if={@show_errors and children(@group) == []} role="alert" class="zaq-field-error">
        This group needs at least one condition.
      </p>
      <div :for={{entry, index} <- Enum.with_index(children(@group))} class="space-y-2">
        <.editor
          :if={group?(entry)}
          id={@id}
          group={entry}
          fields={@fields}
          target={@target}
          path={@path ++ [index]}
          show_errors={@show_errors}
        />
        <.comparison
          :if={not group?(entry)}
          id={@id}
          entry={entry}
          fields={@fields}
          path={@path ++ [index]}
        />
        <Button.button
          variant={:tertiary}
          phx-click="condition_remove"
          phx-target={@target}
          phx-value-path={encode_path(@path ++ [index])}
          aria-label={"Remove condition item #{index + 1}"}
        >
          Remove
        </Button.button>
      </div>
      <div class="flex flex-wrap gap-2">
        <Button.button
          variant={:secondary}
          phx-click="condition_add"
          phx-target={@target}
          phx-value-path={encode_path(@path)}
        >
          Add condition
        </Button.button>
        <Button.button
          variant={:secondary}
          phx-click="condition_group"
          phx-target={@target}
          phx-value-path={encode_path(@path)}
        >
          Add group
        </Button.button>
      </div>
    </fieldset>
    """
  end

  defp comparison(assigns) do
    key = catalog_key(assigns.entry["key"])
    field = Map.get(assigns.fields, key, %{})
    op = Map.get(assigns.entry, "op", "eq")

    assigns =
      assign(assigns,
        field: field,
        key: key,
        op: op,
        operator_labels: @operator_labels
      )

    ~H"""
    <div class="grid grid-cols-1 gap-2 md:grid-cols-3">
      <.field_select
        id={control_id(@id, @path, "key")}
        name={name(@path, "key")}
        value={@key}
        fields={@fields}
      />
      <Select.select
        id={control_id(@id, @path, "op")}
        name={name(@path, "op")}
        label="Operator"
        value={@op}
        options={
          for op <- Map.get(@field, :operators, []), do: {Map.get(@operator_labels, op, op), op}
        }
      />
      <.value_input
        :if={@op not in ["empty", "not_empty"]}
        id={control_id(@id, @path, "value")}
        name={name(@path, "value")}
        field={@field}
        operator={@op}
        value={@entry["value"]}
      />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :fields, :map, required: true
  attr :value, :any, default: nil
  attr :label, :string, default: "Field"
  attr :empty_label, :string, default: "Select a field"

  @doc "Renders the searchable field catalog used by conditions and previews."
  def field_select(assigns) do
    ~H"""
    <SearchableSelect.searchable_select
      id={@id}
      name={@name}
      label={@label}
      value={@value}
      label_position="block"
      empty_label={@empty_label}
      options={Enum.sort(for {key, field} <- @fields, do: {field.label, key})}
    />
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :field, :map, required: true
  attr :value, :any, required: true
  attr :label, :string, default: "Value"
  attr :operator, :string, default: "eq"

  @doc "Renders the typed input for a field or comparison operand."
  def value_input(assigns) do
    list? = list_operand?(assigns.field[:type], assigns.operator)

    assigns =
      assign(assigns,
        options: if(list?, do: [], else: options(assigns.field)),
        label: if(list?, do: "#{assigns.label} (comma-separated)", else: assigns.label),
        type: if(assigns.field[:type] == :number and not list?, do: "number", else: "text"),
        value: display_value(assigns.value)
      )

    ~H"""
    <Select.select
      :if={@options != []}
      id={@id}
      name={@name}
      label={@label}
      options={@options}
      value={@value}
    />
    <Input.input
      :if={@options == []}
      id={@id}
      name={@name}
      label={@label}
      type={@type}
      value={@value}
    />
    """
  end

  @doc "Applies one structural editor event to a generic Condition tree."
  def change(group, operation, encoded_path, fields) do
    case decode_path(encoded_path) do
      {:ok, path} -> change_at(group, operation, path, fields)
      :error -> group
    end
  end

  defp change_at(group, :remove, path, _fields), do: remove(group, path)

  defp change_at(group, :add, path, fields),
    do: update_entry(group, path, &append(&1, new_comparison(fields)))

  defp change_at(group, :group, path, fields),
    do:
      update_entry(
        group,
        path,
        &append(&1, %{"match" => "all", "conditions" => [new_comparison(fields)]})
      )

  @doc "Checks that every group has at least one child."
  def complete?(%{"conditions" => [first | rest]}) do
    Enum.all?([first | rest], &complete?/1)
  end

  def complete?(%{"conditions" => _}), do: false
  def complete?(%{"key" => key}), do: is_binary(key)
  def complete?(_), do: false

  @doc "Updates the targeted control, preserving values and metadata on untouched comparisons."
  def update_control(group, encoded_path, field, value, fields) do
    case decode_path(encoded_path) do
      {:ok, path} -> update_entry(group, path, &update_field(&1, field, value, fields))
      :error -> group
    end
  end

  defp update_field(entry, "match", match, _) when match in ["all", "any"],
    do: if(group?(entry), do: Map.put(entry, "match", match), else: entry)

  defp update_field(entry, "key", key, fields),
    do:
      if(not group?(entry) and key != catalog_key(entry["key"]) and Map.has_key?(fields, key),
        do: comparison_for(key, fields),
        else: entry
      )

  defp update_field(entry, "op", op, fields) do
    field = Map.get(fields, catalog_key(entry["key"]), %{})

    cond do
      op not in Map.get(field, :operators, []) -> entry
      op in ["empty", "not_empty"] -> entry |> Map.put("op", op) |> Map.delete("value")
      true -> Map.merge(entry, %{"op" => op, "value" => operand_for_operator(entry, field, op)})
    end
  end

  defp update_field(entry, "value", value, fields) do
    field = Map.get(fields, catalog_key(entry["key"]), %{})
    op = entry["op"] || "eq"

    if op in Map.get(field, :operators, []) and op not in ["empty", "not_empty"],
      do: Map.put(entry, "value", parse_value(value, field[:type], op)),
      else: entry
  end

  defp update_field(entry, _, _, _), do: entry

  defp operand_for_operator(entry, field, op) do
    previous = Map.get(entry, "op", "eq")

    cond do
      list_operand?(field[:type], op) -> List.wrap(entry["value"])
      list_operand?(field[:type], previous) -> default_value(field, op)
      true -> Map.get(entry, "value", default_value(field, op))
    end
  end

  defp list_operand?(_type, "in"), do: true
  defp list_operand?(:string_list, op), do: op in ["eq", "neq"]
  defp list_operand?(_type, _op), do: false

  @doc "Converts a submitted value using the type and operator shown by the input."
  def parse_value(value, type, operator \\ "eq")

  def parse_value(value, type, "in"),
    do:
      value
      |> String.split(",", trim: true)
      |> Enum.map(&parse_value(String.trim(&1), type))

  def parse_value(value, :string_list, op) when op in ["eq", "neq"],
    do: value |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

  def parse_value("true", :boolean, _), do: true
  def parse_value("false", :boolean, _), do: false

  def parse_value(value, :number, _) do
    case Float.parse(value) do
      {number, ""} -> number
      _ -> value
    end
  end

  def parse_value(value, _, _), do: value

  defp new_comparison(fields),
    do: fields |> Map.keys() |> Enum.sort() |> List.first() |> comparison_for(fields)

  defp comparison_for(key, fields) do
    field = Map.get(fields, key, %{})
    op = field |> Map.get(:operators, ["eq"]) |> List.first()
    %{"key" => key, "op" => op, "value" => default_value(field, op)}
  end

  @doc "Returns the initial value for a field or comparison operand."
  def default_value(field, operator \\ "eq")
  def default_value(%{choices: [{_label, first} | _]}, _), do: first
  def default_value(%{type: :boolean}, _), do: true
  def default_value(%{type: :number}, _), do: 0
  def default_value(%{type: {:enum, [first | _]}}, _), do: first
  def default_value(%{type: :string_list}, op) when op in ["eq", "neq"], do: []
  def default_value(_, _), do: ""

  defp options(%{choices: choices}), do: choices
  defp options(%{type: :boolean}), do: [{"True", "true"}, {"False", "false"}]

  defp options(%{type: {:enum, values}}),
    do: Enum.map(values, &{String.replace(&1, "_", " "), &1})

  defp options(_), do: []

  defp display_value(value) when is_list(value), do: Enum.map_join(value, ", ", &display_value/1)

  defp display_value(value) when is_binary(value) or is_number(value) or is_atom(value),
    do: to_string(value)

  defp display_value(value), do: inspect(value)

  defp catalog_key("start." <> key), do: key
  defp catalog_key(key), do: key

  defp group?(entry), do: is_list(entry["conditions"])
  defp children(group), do: Map.get(group, "conditions", [])

  defp append(entry, new) do
    if group?(entry), do: Map.update!(entry, "conditions", &(&1 ++ [new])), else: entry
  end

  defp remove(group, []), do: group

  defp remove(group, path) do
    {parent, [index]} = Enum.split(path, -1)

    update_entry(group, parent, fn entry ->
      if group?(entry),
        do: Map.update!(entry, "conditions", &List.delete_at(&1, index)),
        else: entry
    end)
  end

  defp update_entry(entry, [], update), do: update.(entry)

  defp update_entry(entry, [index | rest], update) do
    if group?(entry) do
      Map.update!(
        entry,
        "conditions",
        &List.update_at(&1, index, fn child -> update_entry(child, rest, update) end)
      )
    else
      entry
    end
  end

  defp encode_path(path), do: Enum.join(["root" | path], "-")
  defp decode_path("root"), do: {:ok, []}

  defp decode_path("root-" <> indices) when byte_size(indices) <= 120 do
    indices
    |> String.split("-")
    |> Enum.reduce_while({:ok, []}, fn index, {:ok, path} ->
      case Integer.parse(index) do
        {number, ""} when number in 0..100 -> {:cont, {:ok, [number | path]}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, path} -> {:ok, Enum.reverse(path)}
      :error -> :error
    end
  end

  defp decode_path(_), do: :error
  defp name(path, field), do: "condition[#{encode_path(path)}][#{field}]"
  defp control_id(id, path, field), do: "#{id}-#{encode_path(path)}-#{field}"
end
