defmodule ZaqWeb.Components.ExtensionUI.Submission do
  @moduledoc """
  Encodes browser values for the native form that owns the submitting control.
  Browser field names are local node IDs; the Engine validates typed binding
  IDs and values again before forwarding them to Gateway.
  """

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{
    UiArgument,
    UiFormValues,
    UiPayload,
    UiSelection,
    UiValue
  }

  alias ZaqWeb.Components.ExtensionUI.BrowserScalar

  @doc "Encodes submitted fields from a validated native form."
  def values(view, form_id, fields, protected \\ %{})

  def values(view, form_id, fields, protected)
      when is_map(fields) and is_map(protected) and map_size(fields) + map_size(protected) <= 32 do
    inputs = inputs(view, form_id)
    bindings = view.forms[form_id].bindings

    with {:ok, arguments} <- encode_fields(fields, inputs, bindings, false),
         {:ok, payloads} <- encode_fields(protected, inputs, bindings, true) do
      {:ok, %UiFormValues{fields: arguments, protected_text: payloads}}
    end
  end

  def values(_view, _form_id, _fields, _protected), do: :error

  @doc "Uses a log-filtered namespace for fields of provider-bound forms."
  def field_namespace(view, form_id) do
    if form_id in (get_in(view.action_bindings, [:forms]) || []),
      do: "provider_action_fields",
      else: "fields"
  end

  @doc "Returns the input nodes belonging to the validated form."
  def inputs(view, form_id), do: collect_fields(view.graph.nodes, form_id, %{})

  @doc "Transfers ordinary edits within a form whose bindings the Engine revalidated."
  def recovery_edits(old, view, form_id) do
    previous =
      for {_, %{node: node}} <- inputs(old.view, form_id),
          {:ok, value} <- [Map.fetch(old.ordinary_edits, node.node_id)],
          into: %{},
          do: {node.binding.id, value}

    for {_, %{node: node}} <- inputs(view, form_id),
        %{protected?: false} <- [view.forms[form_id].bindings[node.binding.id]],
        {:ok, value} <- [Map.fetch(previous, node.binding.id)],
        into: %{},
        do: {node.node_id, value}
  end

  defp encode_fields(fields, inputs, bindings, protected?) do
    Enum.reduce_while(fields, {:ok, []}, fn {key, value}, {:ok, encoded} ->
      case encode_input(Map.get(inputs, key), bindings, value, protected?) do
        {:ok, field} -> {:cont, {:ok, [field | encoded]}}
        :omit -> {:cont, {:ok, encoded}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp encode_input(%{node: %{binding: binding}, profile: profile}, bindings, value, protected?) do
    case Map.get(bindings, binding.id) do
      %{protected?: ^protected?} -> encode_field(binding, profile, value, protected?)
      _invalid_field -> :error
    end
  end

  defp encode_input(nil, _bindings, _value, _protected?), do: :error

  defp encode_field(%{id: id}, _profile, value, true)
       when is_binary(value) and byte_size(value) <= 4096 do
    if String.valid?(value),
      do: {:ok, %UiPayload{binding_id: id, kind: :PAYLOAD_KIND_PROTECTED_TEXT, data: value}},
      else: :error
  end

  defp encode_field(%{id: id, value_kind: kind}, profile, value, false) do
    case encode(profile.binding, kind, value) do
      {:ok, encoded} -> {:ok, %UiArgument{id: id, value: %UiValue{value: encoded}}}
      :omit -> :omit
      :error -> :error
    end
  end

  defp encode_field(_binding, _profile, _value, _protected?), do: :error

  defp collect_fields(nodes, id, fields) do
    case Map.fetch!(nodes, id) do
      %{profile: %{kind: kind}} = entry when kind in [:field, :file_picker] ->
        Map.put(fields, Integer.to_string(id), entry)

      %{node: node} ->
        for region <- node.regions, child <- region.child_ids, reduce: fields do
          fields -> collect_fields(nodes, child, fields)
        end
    end
  end

  defp encode(profile, _kind, "") when profile in [:number, :date, :single_choice], do: :omit

  defp encode(profile, kind, value) when profile in [:boolean, :text, :number, :date],
    do: BrowserScalar.parse(kind, value)

  defp encode(:single_choice, _kind, id) when is_binary(id) and byte_size(id) in 1..128 do
    {:ok, {:selection, %UiSelection{option_ids: [id]}}}
  end

  defp encode(:multi_choice, _kind, ids) when is_list(ids) do
    # The hidden empty option distinguishes a cleared browser picker from an omitted field.
    ids = List.delete(ids, "")

    if Enum.count_until(ids, 65) <= 64 and
         Enum.all?(ids, &(is_binary(&1) and byte_size(&1) in 1..128)) do
      {:ok, {:selection, %UiSelection{option_ids: ids}}}
    else
      :error
    end
  end

  defp encode(_profile, _kind, _value), do: :error
end
