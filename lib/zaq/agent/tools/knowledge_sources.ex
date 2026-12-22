defmodule Zaq.Agent.Tools.KnowledgeSources do
  @moduledoc "Source declarations from knowledge chunks, keyed by their citation path."

  @type entry :: String.t() | map()

  @doc "Schema for the source entries emitted by knowledge tools."
  def schema do
    Zoi.list(Zoi.object(%{"path" => Zoi.string(), "label" => Zoi.optional(Zoi.string())}))
  end

  @doc "Declares each returned path and includes a filename when retrieval supplied one."
  @spec from_chunks([map()]) :: [map()]
  def from_chunks(chunks) do
    sources =
      for %{"source" => path} = chunk <- chunks, is_binary(path) and path != "" do
        case chunk["source_label"] do
          label when is_binary(label) and label != "" -> %{"path" => path, "label" => label}
          _ -> %{"path" => path}
        end
      end

    deduplicate(sources)
  end

  @doc "Keeps first occurrence order and the first available label for each path."
  def deduplicate(sources) do
    by_path = index(sources)

    for source <- Enum.uniq_by(sources, &path/1), key = path(source), do: Map.fetch!(by_path, key)
  end

  @doc "Indexes declarations by path for citation validation."
  def index(sources) do
    for source <- sources, key = path(source), reduce: %{} do
      by_path -> Map.update(by_path, key, source, &prefer_labeled(&1, source))
    end
  end

  def path(%{"path" => path}) when is_binary(path) and path != "", do: path
  def path(%{path: path}) when is_binary(path) and path != "", do: path
  def path(path) when is_binary(path) and path != "", do: path
  def path(_source), do: nil

  def label(%{"label" => label}) when is_binary(label) and label != "", do: label
  def label(%{label: label}) when is_binary(label) and label != "", do: label
  def label(_source), do: nil

  defp prefer_labeled(first, next) do
    if is_nil(label(first)) and not is_nil(label(next)), do: next, else: first
  end
end
