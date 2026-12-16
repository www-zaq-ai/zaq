defmodule Zaq.E2E.DocumentProcessorFake do
  @moduledoc false

  @behaviour Zaq.DocumentProcessorBehaviour

  import Ecto.Query

  alias Zaq.E2E.ProcessorState
  alias Zaq.Ingestion.{Chunk, ChunkRefresh, Document, DocumentAccess, DocumentChunker}
  alias Zaq.Repo
  alias Zaq.Storage.FileExplorer

  @impl true
  def prepare_file_chunks(file_path, opts) do
    # Ingestion materializes a file under a temporary name: its title is the file's name.
    name = Keyword.get(opts, :document_title) || Path.basename(file_path)

    case ProcessorState.check_and_consume(name) do
      :fail -> {:error, "Structural error: simulated e2e failure"}
      :ok -> prepare_document(file_path, opts)
    end
  end

  defp prepare_document(file_path, opts) do
    with {:ok, content} <- File.read(file_path),
         {:ok, source} <- extract_source(file_path, opts),
         :ok <- maybe_write_temporary_markdown(file_path, source),
         source_metadata = document_metadata(opts),
         {:ok, document} <-
           Document.upsert(
             %{source: source, content: content, metadata: source_metadata},
             Keyword.fetch!(opts, :refresh_requested_at),
             reset_chunks?: Keyword.fetch!(opts, :reset_chunks)
           ) do
      {:ok, document, [{%{"content" => String.slice(String.trim(content), 0, 4000)}, 1}]}
    end
  end

  @impl true
  def store_chunk_with_metadata(chunk, document_id, chunk_index, requested_at) do
    with {:ok, result} <-
           ChunkRefresh.pipeline_write(
             document_id,
             fn ->
               Chunk.create(%{
                 document_id: document_id,
                 content: chunk.content,
                 chunk_index: chunk_index,
                 section_path: [],
                 metadata: %{"synthetic" => true}
               })
             end,
             requested_at
           ) do
      result
    end
  end

  def seed_file!(file_path) do
    requested_at = DateTime.utc_now()

    {:ok, document, [{%{"content" => content}, index}]} =
      prepare_file_chunks(file_path, refresh_requested_at: requested_at, reset_chunks: true)

    {:ok, _chunk} =
      store_chunk_with_metadata(
        %DocumentChunker.Chunk{content: content},
        document.id,
        index,
        requested_at
      )

    :ok
  end

  defp maybe_write_temporary_markdown(file_path, source) do
    if Path.extname(file_path) in [".pdf", ".docx", ".pptx", ".xlsx", ".png", ".jpg", ".jpeg"] do
      File.write(Path.rootname(file_path) <> ".md", "# Converted\n\nGenerated for `#{source}`.\n")
    else
      :ok
    end
  end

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

  defp extract_source(file_path) do
    base = FileExplorer.base_path() |> Path.expand()
    expanded = Path.expand(file_path)

    source =
      case String.split(expanded, base <> "/", parts: 2) do
        [_, rel] when rel != "" -> rel
        _ -> Path.basename(file_path)
      end

    {:ok, source}
  end

  defp extract_source(file_path, opts) do
    case Keyword.get(opts, :source_override) do
      source when is_binary(source) and source != "" -> {:ok, source}
      _ -> extract_source(file_path)
    end
  end

  defp document_metadata(opts), do: Keyword.get(opts, :document_metadata, %{})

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
