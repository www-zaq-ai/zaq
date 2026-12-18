defmodule Zaq.Ingestion.ChunkPreparation do
  @moduledoc "Builds ordered, searchable chunks and embedding inputs without persisting them."

  alias Zaq.Ingestion.{DocumentChunker, DocumentConversion, DocumentProcessor}

  @doc "Prepares an input document using the standalone or worker content limit."
  def prepare(request, context \\ %{})

  def prepare(%{content: content} = request, context) when is_binary(content) do
    limit = DocumentConversion.markdown_limit(context)
    format = Map.get(request, :format, "markdown")

    cond do
      byte_size(content) > limit -> {:error, :content_too_large}
      not String.valid?(content) -> {:error, :invalid_content}
      format not in ["markdown", "text"] -> {:error, :invalid_content}
      true -> {:ok, %{chunks: split(content, format)}}
    end
  end

  def prepare(_request, _context), do: {:error, :invalid_content}

  defp split(content, format) do
    layout = if format == "text", do: :text, else: :markdown

    content
    |> DocumentChunker.indexed_chunks(layout)
    |> Enum.map(fn {chunk, index} ->
      %{
        chunk_index: index,
        content: chunk.content,
        tokens: chunk.tokens,
        section_path: chunk.section_path,
        metadata: DocumentProcessor.build_metadata(chunk),
        embedding_input: chunk.embedding_input
      }
    end)
  end
end
