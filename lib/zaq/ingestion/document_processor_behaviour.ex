defmodule Zaq.DocumentProcessorBehaviour do
  @moduledoc """
  Processing contract for the ingestion workers.

  Preparation receives `:refresh_requested_at`, `:reset_chunks`, and an
  optional `:on_progress` callback. It establishes the document generation
  and returns string-keyed chunk payloads with their one-based indices.
  Chunk storage uses the same request timestamp and returns `:stale_refresh`
  if a newer generation or reservation fences the write.
  """
  alias Zaq.Ingestion.{Chunk, Document, DocumentChunker}

  @type indexed_payload :: {map(), pos_integer()}

  @callback prepare_file_chunks(String.t(), keyword()) ::
              {:ok, Document.t(), [indexed_payload()]} | {:error, term()}
  @callback store_chunk_with_metadata(
              %DocumentChunker.Chunk{},
              pos_integer(),
              pos_integer(),
              DateTime.t()
            ) ::
              {:ok, %Chunk{}} | {:error, term()}
end
