defmodule Zaq.E2E.DocumentProcessorFake do
  @moduledoc false

  import Ecto.Query

  alias Zaq.Ingestion.{Chunk, Document, DocumentAccess}
  alias Zaq.Repo

  def query_extraction(query, access_opts \\ []) do
    person_id = Keyword.get(access_opts, :person_id)
    team_ids = Keyword.get(access_opts, :team_ids, [])
    skip_permissions = Keyword.get(access_opts, :skip_permissions, false)
    mode = Keyword.get(access_opts, :search_mode, :hybrid)

    terms =
      if mode == :keyword,
        do:
          access_opts
          |> Keyword.get(:lexical_terms, [])
          |> Enum.flat_map(&tokenize/1)
          |> Enum.uniq(),
        else: tokenize(query)

    docs =
      Repo.all(from(d in Document))
      |> Enum.map(fn doc -> {score_document(doc, terms), doc} end)

    docs =
      if skip_permissions do
        docs
      else
        filter_by_permissions(docs, person_id, team_ids)
      end

    matches =
      docs
      |> Enum.filter(fn {score, _doc} -> score > 0 end)
      |> Enum.sort_by(fn {score, doc} -> {-score, doc.source} end)
      |> Enum.take(8)
      |> Enum.map(fn {score, doc} -> to_extraction(doc, score, mode) end)

    fallback =
      docs
      |> Enum.sort_by(fn {_score, doc} -> doc.source end)
      |> Enum.take(3)
      |> Enum.map(fn {score, doc} -> to_extraction(doc, score, mode) end)

    {:ok, if(matches == [], do: fallback, else: matches)}
  end

  defdelegate limit_chunks(chunks, maximum \\ 100, token_budget \\ nil),
    to: Zaq.Ingestion.DocumentProcessor

  defp tokenize(query) do
    query
    |> to_string()
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\s]/u, " ")
    |> String.split(~r/\s+/, trim: true)
    |> Enum.uniq()
  end

  defp score_document(_doc, []), do: 0

  defp score_document(doc, terms) do
    source = String.downcase(doc.source || "")
    content = String.downcase(doc.content || "")

    Enum.reduce(terms, 0, fn term, acc ->
      source_bonus = if String.contains?(source, term), do: 4, else: 0
      content_bonus = if String.contains?(content, term), do: 1, else: 0
      acc + source_bonus + content_bonus
    end)
  end

  defp to_extraction(doc, score, mode) do
    chunk = Chunk.get_by_index(doc.id, 1)

    %{
      "content" => compact_content(doc.content),
      "source" => doc.source,
      "chunk_id" => chunk && chunk.id,
      "document_id" => doc.id,
      "chunk_index" => 1,
      "section_path" => if(chunk, do: chunk.section_path, else: []),
      "previous_chunk_id" => nil,
      "next_chunk_id" => nil,
      "direct_match" => not is_nil(chunk),
      "bm25_score" => if(mode in [:keyword, :hybrid], do: score),
      "vector_distance" => if(mode in [:semantic, :hybrid], do: 1.0 / (score + 1)),
      "rrf_score" => if(mode == :hybrid, do: 1.0)
    }
  end

  defp filter_by_permissions(docs, nil, _team_ids), do: docs

  defp filter_by_permissions(docs, person_id, team_ids) do
    doc_ids = Enum.map(docs, fn {_, d} -> d.id end)
    permitted = DocumentAccess.list_permitted_document_ids(person_id, team_ids, doc_ids)
    permitted_set = MapSet.new(permitted)

    Enum.map(docs, fn {score, doc} ->
      if MapSet.member?(permitted_set, doc.id), do: {score, doc}, else: {0, doc}
    end)
  end

  defp compact_content(content) do
    content
    |> to_string()
    |> String.split(~r/\R+/, trim: true)
    |> Enum.take(5)
    |> Enum.join(" ")
    |> String.slice(0, 600)
  end
end
