defmodule Zaq.Agent.Tools.Ingestion.StoreEmbeddedChunksTest do
  use Zaq.DataCase, async: false

  import Zaq.Ingestion.ChunkFixtures, only: [list_chunks_by_document: 1]

  alias Zaq.AccountsFixtures
  alias Zaq.Agent.OpaqueAliases
  alias Zaq.Agent.Tools.Ingestion.{ChunkContent, ConvertDocumentToMarkdown, StoreEmbeddedChunks}
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Event
  alias Zaq.Ingestion.{Api, Chunk, ChunkRefresh, Document, EmbeddedChunkStorage}
  alias Zaq.NodeRouterMock
  alias Zaq.SystemConfigFixtures

  import Mox

  @dimension 1536

  setup :verify_on_exit!

  setup do
    SystemConfigFixtures.seed_embedding_config(%{model: "storage-model", dimension: @dimension})
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})

    record = %Record{
      id: "storage-fixture",
      kind: :file,
      name: "source.pdf",
      permissions: [],
      attributes: %{"provider" => "google_drive", "config_id" => "42"}
    }

    {:ok, record} =
      Provenance.seal(record, %{
        "provider" => "google_drive",
        "config_id" => 42,
        "source_metadata" => %{"name" => record.name}
      })

    %{context: %{actor: %{user_id: user.id}, node_router: NodeRouterMock}, record: record}
  end

  test "lets the maximum database index through and rejects oversized indices before setup", %{
    context: context,
    record: record
  } do
    :ok = Chunk.create_table(@dimension)
    {:ok, %{chunks: [chunk]}} = Jido.Exec.run(ChunkContent, %{content: "Indexed content"}, %{})
    max_index = 2_147_483_647
    item = item(%{chunk | chunk_index: max_index}, List.duplicate(0.1, @dimension))
    id = Ecto.UUID.generate()
    input = %{attempt_id: id, record: record, markdown: "Original", items: [item]}
    assert {:ok, ^id} = ChunkRefresh.reserve(id, record, context)
    expect_role()

    assert {:ok, %{document_id: doc_id, results: [%{status: "stored", chunk_index: ^max_index}]}} =
             execute(Map.put(input, :reservation_id, id), context)

    for key <- [:chunk, :embedding], bad_index <- [0, max_index + 1] do
      invalid_item = put_in(item, [key, :chunk_index], bad_index)

      invalid = %{
        input
        | attempt_id: Ecto.UUID.generate(),
          markdown: "Invalid",
          items: [invalid_item]
      }

      assert {:error, :invalid_chunk_storage_input} = EmbeddedChunkStorage.store(invalid, context)
    end

    assert %{content: "Indexed content"} = Chunk.get_by_index(doc_id, max_index)
  end

  test "stores the exact Markdown carried by an Agent content reference", %{
    context: context,
    record: record
  } do
    :ok = Chunk.create_table(@dimension)
    scope = make_ref()
    context = Map.put(context, :opaque_alias_scope, scope)
    on_exit(fn -> OpaqueAliases.clear_scope(scope) end)
    markdown = String.duplicate("# Original\n\nVerbatim Markdown.\n\n", 550)
    assert byte_size(markdown) > 16_384

    assert {:ok, {:ok, %{content: "doc_" <> _ = reference}, []}} =
             OpaqueAliases.alias_tool_result(
               %{action_module: ConvertDocumentToMarkdown},
               {:ok, %{content: markdown}, []},
               context
             )

    {:ok, %{chunks: [chunk]}} = Jido.Exec.run(ChunkContent, %{content: "Verbatim Markdown."}, %{})

    call = %{
      action_module: StoreEmbeddedChunks,
      arguments: %{
        attempt_id: Ecto.UUID.generate(),
        record: record,
        markdown: reference,
        items: [item(chunk, List.duplicate(0.1, @dimension))]
      }
    }

    expect_role()
    assert {:ok, %{arguments: input}} = OpaqueAliases.expand_tool_call(call, context)
    assert {:ok, %{document_id: id}} = execute(input, context)
    assert %Document{content: ^markdown} = Repo.get!(Document, id)
  end

  test "stores verbatim chunks, rejects individual invalid vectors, and retries only failures", %{
    context: context,
    record: record
  } do
    markdown = """
    <!-- page: 4 -->
    # Résultats
    Ce texte est écrit en français et doit rester intact dans le document.

    # Final
    This source text belongs to the second chunk.
    """

    {:ok, %{chunks: [first, second]}} = Jido.Exec.run(ChunkContent, %{content: markdown}, %{})
    attempt = Ecto.UUID.generate()
    start = %{attempt_id: attempt, record: record, markdown: markdown}
    valid = item(first, List.duplicate(0.1, @dimension))
    underflow = item(second, List.duplicate(1.0e-12, @dimension))

    expect_role()

    assert {:ok,
            %{
              document_id: document_id,
              attempt_id: ^attempt,
              results: [
                %{chunk_index: 1, status: "stored"},
                %{chunk_index: 2, status: "error", error: "zero_norm_embedding"}
              ]
            }} = execute(Map.put(start, :items, [valid, underflow]), context)

    assert [stored] = list_chunks_by_document(document_id)
    assert stored.content == first.content
    refute stored.content == first.embedding_input
    assert stored.section_path == first.section_path
    assert stored.metadata["start"] == first.metadata.start
    assert stored.metadata["end"] == first.metadata.end
    assert is_binary(stored.language)
    refute Map.has_key?(stored.metadata, "embedding_input")
    refute Map.has_key?(stored, :start)
    refute Map.has_key?(stored, :end)

    expect_role()

    assert {:ok, %{results: [%{status: "already_stored"}, %{chunk_index: 2, status: "stored"}]}} =
             execute(
               %{
                 attempt_id: attempt,
                 items: [valid, item(second, List.duplicate(0.2, @dimension))]
               },
               context
             )

    assert [^stored, %{content: content}] = list_chunks_by_document(document_id)
    assert content == second.content
  end

  test "denies a valid request supplied with only an actorless permission bypass", %{
    record: record
  } do
    chunk = %{chunk_index: 1, content: "text", section_path: [], metadata: %{}}
    expect_role()

    assert {:error, %Jido.Action.Error.ExecutionFailureError{details: %{reason: :unauthorized}}} =
             execute(
               %{
                 attempt_id: Ecto.UUID.generate(),
                 record: record,
                 markdown: "text",
                 items: [item(chunk, List.duplicate(0.1, @dimension))]
               },
               %{skip_permissions: true, node_router: NodeRouterMock}
             )
  end

  test "reports a mismatched chunk association, model, dimension or value per item", %{
    context: context,
    record: record
  } do
    chunk = %{chunk_index: 1, content: "text", section_path: [], metadata: %{}}
    vector = List.duplicate(0.1, @dimension)
    base = item(chunk, vector)

    invalid = [
      %{chunk_index: 2},
      %{model: "another-model"},
      %{vector: [0.1]},
      %{vector: [70_000 | tl(vector)]}
    ]

    items =
      invalid
      |> Enum.with_index(1)
      |> Enum.map(fn {fields, index} ->
        %{
          chunk: %{chunk | chunk_index: index},
          embedding: base.embedding |> Map.put(:chunk_index, index) |> Map.merge(fields)
        }
      end)

    expect_role()

    assert {:ok, %{document_id: id, results: results}} =
             execute(
               %{
                 attempt_id: Ecto.UUID.generate(),
                 record: record,
                 markdown: "text",
                 items: items
               },
               context
             )

    assert Enum.map(results, &{&1.chunk_index, &1.error}) == [
             {1, "embedding_index_mismatch"},
             {2, "embedding_model_mismatch"},
             {3, "dimension_mismatch"},
             {4, "invalid_vector"}
           ]

    assert list_chunks_by_document(id) == []
  end

  test "preserves non-map values for parameter validation" do
    assert {:ok, "not a parameter map"} =
             StoreEmbeddedChunks.on_before_validate_params("not a parameter map")
  end

  test "normalizes structured router errors to a chunk storage failure", %{context: context} do
    request = %{
      attempt_id: Ecto.UUID.generate(),
      items: [
        item(
          %{chunk_index: 1, content: "text", section_path: [], metadata: %{}},
          List.duplicate(0.1, @dimension)
        )
      ]
    }

    actor = context.actor

    expect(NodeRouterMock, :dispatch, fn %Event{
                                           request: ^request,
                                           actor: ^actor,
                                           next_hop: %{destination: :ingestion},
                                           opts: opts
                                         } = event ->
      assert opts[:action] == :store_embedded_chunks
      assert opts[:confidential] == true
      %{event | response: {:error, {:storage_unavailable, "adapter details"}}}
    end)

    assert {:error, :chunk_storage_failed} = StoreEmbeddedChunks.run(request, context)
  end

  defp item(chunk, vector) do
    %{
      chunk: chunk,
      embedding: %{
        chunk_index: chunk.chunk_index,
        dimension: @dimension,
        model: "storage-model",
        vector: vector
      }
    }
  end

  defp expect_role do
    expect(NodeRouterMock, :dispatch, fn %Event{} = event ->
      assert event.opts[:confidential]
      assert event.opts[:action] == :store_embedded_chunks
      Api.handle_event(event, :store_embedded_chunks, %{node_router: NodeRouterMock})
    end)
  end

  defp execute(input, context), do: Jido.Exec.run(StoreEmbeddedChunks, input, context)
end
