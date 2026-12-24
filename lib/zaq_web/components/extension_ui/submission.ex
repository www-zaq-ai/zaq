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

  @doc "Returns the input nodes belonging to the validated form."
  def inputs(view, form_id), do: collect_fields(view.graph.nodes, form_id, %{})

  defp encode_fields(fields, inputs, bindings, protected?) do
    Enum.reduce_while(fields, {:ok, []}, fn {key, value}, {:ok, encoded} ->
      with %{node: %{binding: %{id: id}}, profile: profile} <- Map.get(inputs, key),
           %{protected?: ^protected?} <- Map.get(bindings, id),
           {:ok, field} <- encode_field(id, profile, value, protected?) do
        {:cont, {:ok, [field | encoded]}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  defp encode_field(id, _profile, value, true)
       when is_binary(value) and byte_size(value) <= 4096 do
    if String.valid?(value),
      do: {:ok, %UiPayload{binding_id: id, kind: :PAYLOAD_KIND_PROTECTED_TEXT, data: value}},
      else: :error
  end

  defp encode_field(id, profile, value, false) do
    case encode(profile.binding, value) do
      {:ok, encoded} -> {:ok, %UiArgument{id: id, value: %UiValue{value: encoded}}}
      :error -> :error
    end
  end

  defp encode_field(_id, _profile, _value, _protected?), do: :error

  defp collect_fields(nodes, id, fields) do
    case Map.fetch!(nodes, id) do
      %{profile: %{kind: :field}} = entry ->
        Map.put(fields, Integer.to_string(id), entry)

      %{node: node} ->
        for region <- node.regions, child <- region.child_ids, reduce: fields do
          fields -> collect_fields(nodes, child, fields)
        end
    end
  end

  defp encode(:boolean, value) when value in ["true", "false"],
    do: {:ok, {:boolean_value, value == "true"}}

  defp encode(:single_choice, id) when is_binary(id) and byte_size(id) in 1..128 do
    {:ok, {:selection, %UiSelection{option_ids: [id]}}}
  end

  defp encode(_profile, _value), do: :error
end
