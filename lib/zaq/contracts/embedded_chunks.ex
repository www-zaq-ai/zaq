defmodule Zaq.Contracts.EmbeddedChunks do
  @moduledoc "The shared request contract for storing chunks and their vectors."

  alias Zaq.Contracts.Record

  @max_items 16
  @max_chunk_index 2_147_483_647

  @doc "Builds the storage contract with the vector representation accepted by the caller."
  def schema(vector_schema \\ Zoi.list() |> Zoi.max(4000)) do
    chunk =
      Zoi.object(%{
        chunk_index: chunk_index_schema(),
        content: Zoi.string() |> Zoi.min(1) |> Zoi.max(65_536),
        section_path: Zoi.list(Zoi.string()),
        metadata: Zoi.map()
      })

    embedding =
      Zoi.object(%{
        chunk_index: chunk_index_schema(),
        model: Zoi.string(),
        dimension: Zoi.integer(),
        vector: vector_schema
      })

    Zoi.object(
      %{
        attempt_id: Zoi.string(description: "Stable UUID for the refresh"),
        reservation_id:
          Zoi.string(description: "Reservation returned by an early refresh request")
          |> Zoi.optional(),
        record:
          Zoi.object(
            %{provenance_ref: Zoi.string()},
            coerce: true,
            unrecognized_keys: :preserve,
            metadata: [zaq_semantic_type: Record.semantic_type()],
            description:
              "DownloadDocument Record with verified source provenance; required on start"
          )
          |> Zoi.optional(),
        markdown:
          Zoi.string(
            description: "Converted Markdown or its scoped content reference; required on start",
            metadata: [zaq_semantic_type: :document_content]
          )
          |> Zoi.optional(),
        items:
          Zoi.list(Zoi.object(%{chunk: chunk, embedding: embedding}))
          |> Zoi.min(1)
          |> Zoi.max(@max_items)
      },
      unrecognized_keys: :error
    )
  end

  defp chunk_index_schema, do: Zoi.integer() |> Zoi.positive() |> Zoi.max(@max_chunk_index)
end
