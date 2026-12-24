defmodule Zaq.Engine.Extension.UI.Content do
  @moduledoc false

  alias Zaq.Engine.Extension.Rpc.Gateway.V1.UiContent
  alias Zaq.Engine.Extension.UI.{Fields, Value}

  @tones [:NEUTRAL, :INFO, :SUCCESS, :WARNING, :ERROR]

  @doc "Validates the recognized content fields for the selected renderer or reply notice."
  @spec validate(UiContent.t() | nil, atom() | nil, [String.t()]) ::
          :ok | {:error, :invalid_content}
  def validate(content, profile, icons) do
    if valid?(content, profile, icons), do: :ok, else: {:error, :invalid_content}
  end

  defp valid?(nil, profile, _icons), do: profile in [nil, :optional_label]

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

  defp valid?(_content, _profile, _icons), do: false

  defp valid_scalar_content?(content) do
    (is_nil(content.label) or Value.label?(content.label)) and exactly_one_scalar?(content)
  end

  defp exactly_one_scalar?(%{value: nil, text: text}), do: Value.text?(text)
  defp exactly_one_scalar?(%{value: value, text: nil}), do: match?({:ok, _}, Value.scalar(value))
  defp exactly_one_scalar?(_content), do: false
end
