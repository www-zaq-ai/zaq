defmodule Zaq.Contracts.Citation do
  @moduledoc "Public citation references for web clients that cannot open internal document paths."

  @doc "Adds display fields and their original numbering, omitting internal source identities."
  def put_public_sources(message, sources) do
    case public_sources(sources) do
      [] -> Map.delete(message, :sources)
      references -> Map.put(message, :sources, references)
    end
  end

  defp public_sources(sources) when is_list(sources) do
    for %{"index" => index, "type" => type} = source <- sources,
        is_integer(index) and index > 0 and type in ["document", "memory"],
        do: public_source(source, index, type)
  end

  defp public_sources(_sources), do: []

  defp public_source(source, index, type) do
    reference = %{"index" => index, "type" => type}

    case source["label"] do
      label when is_binary(label) and label != "" -> Map.put(reference, "label", label)
      _ -> reference
    end
  end
end
