defmodule Zaq.Engine.Extension.UI.Content do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.{UiContent, UiValue}
  alias Zaq.Engine.Extension.UI.{Fields, Value}

  @tones [:NEUTRAL, :INFO, :SUCCESS, :WARNING, :ERROR]

  @doc "Validates the recognized content fields for the selected renderer or reply notice."
  @spec validate(UiContent.t() | nil, atom() | nil, [String.t()]) ::
          :ok | {:error, :invalid_content}
  def validate(content, profile, icons) do
    if valid?(content, profile, icons), do: :ok, else: {:error, :invalid_content}
  end

  defp valid?(nil, profile, _icons), do: profile in [nil, :optional_label, :optional_plain_label]

  defp valid?(%UiContent{} = content, profile, _icons) when profile in [:label, :optional_label],
    do: Fields.only?(content, [:label]) and Value.label?(content.label)

  defp valid?(%UiContent{} = content, :field, _icons),
    do:
      Fields.only?(content, [:label, :hint]) and Value.label?(content.label) and
        (is_nil(content.hint) or Value.text?(content.hint))

  defp valid?(%UiContent{} = content, :text, _icons),
    do: Fields.only?(content, [:text]) and Value.label?(content.text)

  defp valid?(%UiContent{} = content, :notice, _icons),
    do:
      Fields.only?(content, [:text, :tone]) and Value.label?(content.text) and
        (is_nil(content.tone) or content.tone in @tones)

  defp valid?(%UiContent{} = content, :banner, _icons),
    do:
      Fields.only?(content, [:label, :text, :tone]) and optional_plain?(content.label) and
        (is_nil(content.text) or Value.label?(content.text)) and
        (is_nil(content.tone) or content.tone in @tones)

  defp valid?(%UiContent{value: %UiValue{value: {:string_value, key}}} = content, profile, _)
       when profile in [:host_link, :host_value] do
    Fields.only?(content, [:label, :value]) and
      Value.identifier?(key) and Regex.match?(~r/\A[a-z][a-z0-9]*(?:[.-][a-z0-9]+)*\z/, key) and
      if profile == :host_link,
        do: Value.plain?(content.label),
        else: optional_plain?(content.label)
  end

  defp valid?(%UiContent{} = content, :icon, icons),
    do:
      Fields.only?(content, [:label, :icon_key]) and Value.label?(content.label) and
        content.icon_key in icons

  defp valid?(%UiContent{} = content, :scalar, _icons),
    do: Fields.only?(content, [:text, :value, :label]) and valid_scalar_content?(content)

  defp valid?(%UiContent{} = content, :badge, _icons),
    do:
      Fields.only?(content, [:text, :value, :label, :tone]) and valid_scalar_content?(content) and
        (is_nil(content.tone) or content.tone in @tones)

  defp valid?(%UiContent{} = content, profile, _icons)
       when profile in [:plain_label, :optional_plain_label],
       do: Fields.only?(content, [:label]) and Value.plain?(content.label)

  defp valid?(%UiContent{} = content, :plain_text, _icons),
    do: Fields.only?(content, [:text]) and Value.plain?(content.text)

  defp valid?(%UiContent{} = content, :plain_field, _icons),
    do:
      Fields.only?(content, [:label, :hint]) and Value.plain?(content.label) and
        optional_plain?(content.hint)

  defp valid?(%UiContent{} = content, :accessible_label, _icons),
    do:
      Fields.only?(content, [:label, :hint]) and Value.plain?(content.label) and
        Value.plain?(content.hint) and byte_size(content.hint) <= 256

  defp valid?(%UiContent{} = content, :datetime_seconds, _icons),
    do:
      Fields.only?(content, [:label, :value]) and optional_plain?(content.label) and
        match?({:ok, {:UI_VALUE_KIND_UTC_SECONDS, _}}, Value.scalar(content.value))

  defp valid?(%UiContent{} = content, :metric, _icons) do
    Fields.only?(content, [:label, :value, :tone]) and Value.plain?(content.label) and
      (is_nil(content.tone) or content.tone in @tones) and
      case Value.scalar(content.value) do
        {:ok, {kind, _value}} -> kind in [:UI_VALUE_KIND_INTEGER, :UI_VALUE_KIND_NUMBER]
        :error -> false
      end
  end

  defp valid?(%UiContent{} = content, :result_ref, _icons),
    do:
      Fields.only?(content, [:label, :value]) and optional_plain?(content.label) and
        (is_nil(content.label) or byte_size(content.label) <= 128) and
        match?(%UiValue{value: {:integer_value, value}} when value in 1..16, content.value)

  defp valid?(_content, _profile, _icons), do: false

  defp optional_plain?(nil), do: true
  defp optional_plain?(value), do: Value.plain?(value)

  defp valid_scalar_content?(content) do
    (is_nil(content.label) or Value.label?(content.label)) and exactly_one_scalar?(content)
  end

  defp exactly_one_scalar?(%{value: nil, text: text}), do: Value.text?(text)
  defp exactly_one_scalar?(%{value: value, text: nil}), do: match?({:ok, _}, Value.scalar(value))
  defp exactly_one_scalar?(_content), do: false
end
