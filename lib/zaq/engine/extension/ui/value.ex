defmodule Zaq.Engine.Extension.UI.Value do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiValue

  @max_identifier_bytes 128
  @max_text_bytes 4096
  @scalar_kinds [
    :UI_VALUE_KIND_BOOLEAN,
    :UI_VALUE_KIND_INTEGER,
    :UI_VALUE_KIND_NUMBER,
    :UI_VALUE_KIND_STRING,
    :UI_VALUE_KIND_UTC_SECONDS,
    :UI_VALUE_KIND_DATE
  ]

  @doc "Checks whether the recognized kind is suitable for a public argument."
  @spec scalar_kind?(term()) :: boolean()
  def scalar_kind?(kind), do: kind in @scalar_kinds

  @doc "Extracts a validated scalar and represents dates as comparable Gregorian days."
  @spec scalar(UiValue.t()) :: {:ok, {atom(), boolean() | number() | String.t()}} | :error
  def scalar(%UiValue{value: {:boolean_value, value}}) when is_boolean(value),
    do: {:ok, {:UI_VALUE_KIND_BOOLEAN, value}}

  def scalar(%UiValue{value: {:integer_value, value}})
      when is_integer(value) and value in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
      do: {:ok, {:UI_VALUE_KIND_INTEGER, value}}

  def scalar(%UiValue{value: {:number_value, value}}) when is_float(value),
    do: {:ok, {:UI_VALUE_KIND_NUMBER, value}}

  def scalar(%UiValue{value: {:string_value, value}}) do
    if text?(value), do: {:ok, {:UI_VALUE_KIND_STRING, value}}, else: :error
  end

  def scalar(%UiValue{value: {:utc_seconds, value}})
      when is_integer(value) and value in 0..253_402_300_799,
      do: {:ok, {:UI_VALUE_KIND_UTC_SECONDS, value}}

  def scalar(%UiValue{
        value:
          {:date_iso,
           <<_year::binary-size(4), "-", _month::binary-size(2), "-", _day::binary-size(2)>> =
             date}
      }) do
    case Date.from_iso8601(date) do
      {:ok, %Date{year: year} = parsed} when year > 0 ->
        {:ok, {:UI_VALUE_KIND_DATE, Date.to_gregorian_days(parsed)}}

      _invalid_date ->
        :error
    end
  end

  def scalar(_value), do: :error

  @doc "Checks bounded UTF-8 text. Explicit empty text is valid."
  @spec text?(term()) :: boolean()
  def text?(value) when is_binary(value) and byte_size(value) <= @max_text_bytes,
    do: String.valid?(value)

  def text?(_value), do: false

  @doc "Checks nonblank display text for a required label or title."
  @spec label?(term()) :: boolean()
  def label?(value), do: text?(value) and String.trim(value) != ""

  @doc "Checks a native profile's plain text, excluding control characters and markup delimiters."
  @spec plain?(term()) :: boolean()
  def plain?(value), do: label?(value) and not Regex.match?(~r/[\p{Cc}<>]/u, value)

  def validation_message?(value),
    do: is_binary(value) and byte_size(value) <= 256 and plain?(value)

  @doc "Checks a bounded, nonempty identifier without interpreting or normalizing it."
  @spec identifier?(term()) :: boolean()
  def identifier?(id) when is_binary(id) and byte_size(id) in 1..@max_identifier_bytes,
    do: String.valid?(id)

  def identifier?(_id), do: false

  @doc "Checks a nonempty bounded opaque scope, handle or revision without decoding it."
  @spec opaque_id?(term()) :: boolean()
  def opaque_id?(id), do: is_binary(id) and byte_size(id) in 1..@max_identifier_bytes

  @doc "The maximum byte size of a UI string, before applying a narrower field limit."
  @spec max_text_bytes() :: pos_integer()
  def max_text_bytes, do: @max_text_bytes
end
