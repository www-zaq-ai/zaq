defmodule Zaq.Ingestion.ChunkFixtures do
  @moduledoc false

  import Ecto.Query

  alias Zaq.Ingestion.Chunk
  alias Zaq.Repo

  def list_chunks_by_document(document_id) do
    Repo.all(
      from chunk in Chunk,
        where: chunk.document_id == ^document_id,
        order_by: [asc: chunk.chunk_index]
    )
  end
end
