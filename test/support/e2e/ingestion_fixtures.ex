defmodule Zaq.E2E.IngestionFixtures do
  @moduledoc false

  alias Zaq.Ingestion.{Chunk, Document}

  def seed_documents!(root) do
    for extension <- ["md", "txt"],
        path <- Path.wildcard(Path.join(root, "**/*.#{extension}")) do
      content = File.read!(path)
      source = Path.relative_to(path, root)
      {:ok, document} = Document.create(%{source: source, content: content})

      {:ok, _chunk} =
        Chunk.create(%{
          document_id: document.id,
          chunk_index: 1,
          content: content |> String.trim() |> String.slice(0, 4000),
          section_path: [],
          metadata: %{"synthetic" => true}
        })
    end

    :ok
  end
end
