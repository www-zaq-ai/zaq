defmodule Zaq.Engine.Extension.UI.Fields do
  @moduledoc false

  @doc "Checks the recognized fields of a protobuf record, including present false and zero."
  @spec only?(struct(), [atom()]) :: boolean()
  def only?(message, allowed) do
    message
    |> Map.from_struct()
    |> Enum.all?(fn
      {field, _value} when field in [:__unknown_fields__, :__protobuf__] -> true
      {_field, absent} when absent in [nil, []] -> true
      {field, _present} -> field in allowed
    end)
  end
end
