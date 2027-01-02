defmodule Zaq.Engine.Extension.ProviderFraming do
  @moduledoc """
  Checks new directional envelopes before protobuf oneof decoding can hide
  competing operations. Unknown future fields do not select an operation.
  """

  import Bitwise

  @payloads [10, 11, 12, 20, 21, 22, 24, 30, 31, 32, 33, 40, 42, 43]
  @carriers [22, 24]

  @doc "Classifies a raw GatewayEnvelope and detects ambiguous provider frames."
  def classify(bytes) do
    case fields(bytes, [1, 2 | @payloads], []) do
      {:ok, fields} -> classify_fields(fields)
      # Let the existing protobuf reader preserve legacy malformed-frame behavior.
      _ -> :legacy
    end
  end

  defp classify_fields(fields) do
    case Enum.filter(fields, fn {tag, _} -> tag in @carriers end) do
      [] -> :legacy
      [{tag, payload}] when is_binary(payload) -> classify_provider(fields, tag, payload)
      _ -> :invalid_provider
    end
  end

  defp classify_provider(fields, tag, payload) do
    if Enum.count(fields, fn {number, _} -> number in @payloads end) == 1 and
         count(fields, 1) == 1 and count(fields, 2) == 1 and valid_payload?(tag, payload),
       do: provider_kind(tag),
       else: :invalid_provider
  end

  defp provider_kind(24), do: :provider_catalog
  defp provider_kind(22), do: :provider_reply

  defp valid_payload?(22, bytes) do
    case fields(bytes, [1, 10, 11, 12, 13, 14], []) do
      {:ok, fields} -> length(fields) == 2 and count(fields, 1) == 1
      _ -> false
    end
  end

  defp valid_payload?(24, bytes) do
    case fields(bytes, [1], []) do
      {:ok, fields} -> count(fields, 1) == 1
      _ -> false
    end
  end

  defp count(fields, tag), do: Enum.count(fields, &match?({^tag, _}, &1))

  defp fields(<<>>, _selected, acc), do: {:ok, acc}

  defp fields(bytes, selected, acc) do
    with {key, rest} when key >= 8 <- varint(bytes, 0, 0),
         {value, rest} <- value(rest, key &&& 7) do
      tag = key >>> 3
      acc = if tag in selected and count(acc, tag) < 2, do: [{tag, value} | acc], else: acc
      fields(rest, selected, acc)
    else
      _ -> :error
    end
  end

  defp value(bytes, 0), do: varint(bytes, 0, 0)
  defp value(<<_::64, rest::binary>>, 1), do: {:fixed, rest}
  defp value(<<_::32, rest::binary>>, 5), do: {:fixed, rest}

  defp value(bytes, 2) do
    with {length, rest} <- varint(bytes, 0, 0),
         <<field::binary-size(^length), rest::binary>> <- rest do
      {field, rest}
    else
      _ -> :error
    end
  end

  defp value(_, _), do: :error

  defp varint(<<byte, rest::binary>>, value, shift) when byte < 128 and shift < 63,
    do: {value ||| byte <<< shift, rest}

  defp varint(<<byte, rest::binary>>, value, 63) when byte < 2,
    do: {value ||| byte <<< 63, rest}

  defp varint(<<byte, rest::binary>>, value, shift) when shift < 63,
    do: varint(rest, value ||| (byte &&& 127) <<< shift, shift + 7)

  defp varint(_, _, _), do: :error
end
