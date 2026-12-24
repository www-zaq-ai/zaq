defmodule ZaqWeb.Components.ExtensionUI.Submission do
  @moduledoc """
  Encodes browser values for the native form that owns the submitting control.
  Browser field names are local node IDs; the Engine validates typed binding
  IDs and values again before forwarding them to Gateway.
  """

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiArgument, UiFormValues, UiSelection, UiValue}

  @doc "Encodes submitted fields from a validated native form."
  def values(view, form_id, fields) when is_map(fields) and map_size(fields) <= 32 do
    inputs = collect_fields(view.graph.nodes, form_id, %{})
    bindings = view.forms[form_id].bindings

    Enum.reduce_while(fields, {:ok, %UiFormValues{}}, fn {key, value}, {:ok, values} ->
      with %{node: %{binding: %{id: id}}, profile: profile} <- Map.get(inputs, key),
           %{protected?: false} <- Map.get(bindings, id),
           {:ok, encoded} <- encode(profile.binding, value) do
        field = %UiArgument{id: id, value: %UiValue{value: encoded}}
        {:cont, {:ok, %{values | fields: [field | values.fields]}}}
      else
        _ -> {:halt, :error}
      end
    end)
  end

  def values(_view, _form_id, _fields), do: :error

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
