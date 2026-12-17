defmodule Zaq.Agent.Tools.Ingestion.DispatchTest do
  use ExUnit.Case, async: true

  alias Zaq.Agent.Tools.Ingestion.{
    ChunkContent,
    ConvertDocumentToMarkdown,
    GenerateEmbeddings,
    IndexDocument,
    SetDocumentWatch,
    StoreEmbeddedChunks
  }

  alias Zaq.Contracts.Record
  alias Zaq.Event

  defmodule ProbeRouter do
    def dispatch(event) do
      send(self(), {:dispatched, event})
      %{event | response: {:error, :probe}}
    end
  end

  test "all ingestion Actions dispatch even when the caller supplies old bypass flags" do
    actor = %{user_id: 42}
    record = %Record{id: "file", kind: :file, content: "document"}

    context = %{
      actor: actor,
      node_router: ProbeRouter,
      ingestion_index: true,
      ingestion_input: true,
      ingestion_watch: true
    }

    operations = [
      {ChunkContent, %{content: "content"}, :chunk_content},
      {ConvertDocumentToMarkdown, %{record: record}, :convert_document_to_markdown},
      {GenerateEmbeddings, %{texts: ["content"]}, :generate_embeddings},
      {IndexDocument, %{record: record, attempt_id: Ecto.UUID.generate()},
       :enqueue_index_document},
      {SetDocumentWatch, %{record: record, watching: true}, :set_document_watch},
      {StoreEmbeddedChunks, %{attempt_id: Ecto.UUID.generate(), items: []},
       :store_embedded_chunks}
    ]

    for {action, request, name} <- operations do
      assert {:error, :probe} = action.run(request, context)

      assert_received {:dispatched,
                       %Event{actor: ^actor, next_hop: %{destination: :ingestion}, opts: opts}}

      assert opts[:action] == name
      assert opts[:confidential]
    end
  end
end
