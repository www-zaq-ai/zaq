defmodule Zaq.Agent.CitationNormalizer do
  @moduledoc false

  alias Zaq.Agent.Tools.KnowledgeSources

  # Branch reset keeps kind/value captures identical for both paired bracket styles.
  @marker_regex ~r/(?|\[\[(source|memory):([^\]]+)\]\]|【(source|memory):([^】]+)】)/u
  @unfinished_marker_regex ~r/(?:\[\[(?:source|memory):[^\]】\r\n]*\]?|【(?:source|memory):[^\]】\r\n]*)(?=\r?\n|\z)/u
  @partial_openers for(
                     opener <- ["[[source:", "[[memory:", "【source:", "【memory:"],
                     length <- 1..(String.length(opener) - 1),
                     do: String.slice(opener, 0, length)
                   )
                   |> Enum.uniq()
                   |> Enum.sort_by(&byte_size/1, :desc)

  @default_memory_labels MapSet.new([
                           "llm-general-knowledge",
                           "llm-reasoning-inference",
                           "llm-linguistic-normalization"
                         ])

  @typedoc """
  Normalized reference map returned by `normalize/3`.

  Runtime shape:
  - `%{"index" => integer(), "type" => "document", "path" => String.t()}`, optionally with `"label"`
  - `%{"index" => integer(), "type" => "memory", "label" => String.t()}`
  """
  @type normalized_reference :: %{required(binary()) => String.t() | pos_integer()}
  @type normalized_result :: %{body: String.t(), sources: [normalized_reference()]}

  @doc """
  Rewrites validated citation markers and removes unfinished markers.

  Use `streaming: true` for cumulative snapshots to also withhold a trailing
  partial opener until the following text disambiguates it.
  """
  @spec normalize(String.t(), [KnowledgeSources.entry()], keyword()) :: normalized_result()
  def normalize(answer, retrieved_sources, opts \\ [])

  def normalize(answer, retrieved_sources, opts)
      when is_binary(answer) and is_list(retrieved_sources) do
    allowed_memory_labels =
      opts
      |> Keyword.get(:memory_labels, MapSet.to_list(@default_memory_labels))
      |> MapSet.new()

    sources_by_path = KnowledgeSources.index(retrieved_sources)
    state = %{next_index: 1, refs: %{}, ordered_refs: []}

    {body, final_state} = normalize_text(answer, sources_by_path, allowed_memory_labels, state)
    body = Regex.replace(@unfinished_marker_regex, body, "")
    body = if opts[:streaming], do: withhold_partial_opener(body), else: body

    %{body: String.trim(body), sources: Enum.reverse(final_state.ordered_refs)}
  end

  def normalize(_answer, _retrieved_sources, _opts), do: %{body: "", sources: []}

  defp withhold_partial_opener(body) do
    case Enum.find(@partial_openers, &String.ends_with?(body, &1)) do
      nil -> body
      opener -> binary_part(body, 0, byte_size(body) - byte_size(opener))
    end
  end

  defp normalize_text(text, sources_by_path, allowed_memory_labels, state) do
    case Regex.run(@marker_regex, text, return: :index) do
      nil ->
        {text, state}

      [{start, len}, {kind_start, kind_len}, {value_start, value_len}] ->
        prefix = binary_part(text, 0, start)
        suffix_start = start + len
        suffix_len = byte_size(text) - suffix_start
        suffix = binary_part(text, suffix_start, suffix_len)

        kind = binary_part(text, kind_start, kind_len)
        value = text |> binary_part(value_start, value_len) |> String.trim()

        {replacement, next_state} =
          resolve_marker(kind, value, sources_by_path, allowed_memory_labels, state)

        {normalized_suffix, final_state} =
          normalize_text(suffix, sources_by_path, allowed_memory_labels, next_state)

        {prefix <> replacement <> normalized_suffix, final_state}
    end
  end

  defp resolve_marker("source", path, sources_by_path, _allowed_memory_labels, state) do
    case Map.fetch(sources_by_path, path) do
      {:ok, source} ->
        reference = %{"type" => "document", "path" => path}

        reference =
          case KnowledgeSources.label(source) do
            nil -> reference
            label -> Map.put(reference, "label", label)
          end

        add_or_reuse_reference({"document", path}, reference, state)

      :error ->
        {"", state}
    end
  end

  defp resolve_marker("memory", value, _sources_by_path, allowed_memory_labels, state) do
    if MapSet.member?(allowed_memory_labels, value) do
      add_or_reuse_reference({"memory", value}, %{"type" => "memory", "label" => value}, state)
    else
      {"", state}
    end
  end

  defp resolve_marker(_kind, _value, _sources_by_path, _allowed_memory_labels, state),
    do: {"", state}

  defp add_or_reuse_reference(key, payload, state) do
    case Map.fetch(state.refs, key) do
      {:ok, index} ->
        {"[#{index}]", state}

      :error ->
        index = state.next_index
        reference = Map.put(payload, "index", index)

        {
          "[#{index}]",
          %{
            state
            | next_index: index + 1,
              refs: Map.put(state.refs, key, index),
              ordered_refs: [reference | state.ordered_refs]
          }
        }
    end
  end
end
