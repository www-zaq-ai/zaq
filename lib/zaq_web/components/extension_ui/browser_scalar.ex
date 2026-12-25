defmodule ZaqWeb.Components.ExtensionUI.BrowserScalar do
  @moduledoc """
  Converts browser strings into the typed scalar values used by extension
  forms and page parameters. Declared field limits are checked by the Engine.
  """

  @doc "Parses a scalar without trimming text or coercing between declared kinds."
  def parse(:UI_VALUE_KIND_STRING, raw) when is_binary(raw) and byte_size(raw) <= 4096,
    do: if(String.valid?(raw), do: {:ok, {:string_value, raw}}, else: :error)

  def parse(:UI_VALUE_KIND_BOOLEAN, "true"), do: {:ok, {:boolean_value, true}}
  def parse(:UI_VALUE_KIND_BOOLEAN, "false"), do: {:ok, {:boolean_value, false}}

  def parse(:UI_VALUE_KIND_INTEGER, raw) when is_binary(raw) and byte_size(raw) in 1..20 do
    case Integer.parse(raw) do
      {value, ""} when value in -9_223_372_036_854_775_808..9_223_372_036_854_775_807 ->
        {:ok, {:integer_value, value}}

      _invalid_integer ->
        :error
    end
  end

  def parse(:UI_VALUE_KIND_UTC_SECONDS, raw) when is_binary(raw) and byte_size(raw) in 1..12 do
    case Integer.parse(raw) do
      {value, ""} when value in 0..253_402_300_799 -> {:ok, {:utc_seconds, value}}
      _invalid_timestamp -> :error
    end
  end

  def parse(:UI_VALUE_KIND_NUMBER, raw) when is_binary(raw) and byte_size(raw) in 1..64 do
    case Float.parse(raw) do
      {value, ""} -> {:ok, {:number_value, value}}
      _invalid_number -> :error
    end
  end

  def parse(
        :UI_VALUE_KIND_DATE,
        <<_::binary-size(4), "-", _::binary-size(2), "-", _::binary-size(2)>> = raw
      ) do
    case Date.from_iso8601(raw) do
      {:ok, %Date{year: year}} when year > 0 -> {:ok, {:date_iso, raw}}
      _invalid_date -> :error
    end
  end

  def parse(_kind, _raw), do: :error
end
