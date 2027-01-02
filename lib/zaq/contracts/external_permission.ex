defmodule Zaq.Contracts.ExternalPermission do
  @moduledoc "The shared key and presentation contract for Gateway-declared permissions."

  @key ~r/\Agateway(?:\.[a-z][a-z0-9_]{0,31}){2,7}\z/
  @control ~r/[\x{0000}-\x{001F}\x{007F}-\x{009F}]/u

  @doc "Notifies the People matrix of changes to Gateway availability or assignments."
  def changes_topic, do: "people:gateway_permissions"

  @doc "Recognizes a canonical Gateway key without creating an atom."
  def key?(key), do: is_binary(key) and byte_size(key) <= 128 and Regex.match?(@key, key)

  @doc "Checks permission presentation without trimming or changing the published value."
  def text?(field, value) when field in [:label, :description, :category] do
    max_bytes = if field == :description, do: 512, else: 128

    is_binary(value) and byte_size(value) in 1..max_bytes and String.valid?(value) and
      String.trim(value) != "" and not Regex.match?(@control, value)
  end
end
