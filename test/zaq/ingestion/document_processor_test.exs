defmodule Zaq.Ingestion.DocumentProcessorTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Mox

  alias Zaq.Accounts.People
  alias Zaq.Agent.TokenEstimator
  alias Zaq.Ingestion
  alias Zaq.Ingestion.Api

  alias Zaq.Ingestion.{
    Chunk,
    Document,
    DocumentChunker,
    DocumentConversion,
    DocumentProcessor,
    FTSBackend
  }

  alias Zaq.Repo
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.IndexingFixtures

  @moduletag capture_log: true

  setup :verify_on_exit!

  test "context limiting uses the caller budget without reading configuration" do
    chunks = Enum.map(1..20, &%{content: "chunk #{&1}"})

    {limited, queries} =
      Zaq.QueryRecorder.capture(fn -> DocumentProcessor.limit_chunks(chunks, 100, 5_000) end)

    assert limited == chunks
    assert queries == []
  end

  test "an empty candidate list does not load LLM configuration" do
    assert {[], []} = Zaq.QueryRecorder.capture(fn -> DocumentProcessor.limit_chunks([]) end)
  end

  test "final result limiting defaults to 100 and supports caller overrides" do
    chunks = Enum.map(1..120, &%{"chunk_id" => &1})
    assert DocumentProcessor.limit_chunks(chunks) == Enum.take(chunks, 100)
    assert DocumentProcessor.limit_chunks(chunks, 3) == Enum.take(chunks, 3)
    assert DocumentProcessor.limit_chunks(chunks, 120) == chunks
  end

  test "invalid maximum result counts are rejected without loading configuration" do
    for maximum <- [0, -1, 1.5, "3", nil] do
      assert {{:error, :invalid_max_total_results}, []} =
               Zaq.QueryRecorder.capture(fn -> DocumentProcessor.limit_chunks([], maximum) end)
    end
  end

  test "the final-limit Ingestion event validates and applies the caller maximum" do
    event =
      Zaq.Event.new(
        %{
          chunks: [%{"chunk_id" => 1}, %{"chunk_id" => 2}],
          max_total_results: 1,
          token_budget: 100
        },
        :ingestion
      )

    assert %{response: {:ok, [%{"chunk_id" => 1}]}} =
             Api.handle_event(event, :limit_knowledge_results, %{})

    invalid = %{event | request: %{chunks: [], max_total_results: 0, token_budget: 100}}

    assert %{response: {:error, :invalid_max_total_results}} =
             Api.handle_event(invalid, :limit_knowledge_results, %{})
  end

  property "final result count is globally bounded without reordering" do
    check all(total <- integer(0..150), maximum <- integer(1..150)) do
      chunks = Enum.map(Enum.take(1..151, total), &%{"chunk_id" => &1})
      limited = DocumentProcessor.limit_chunks(chunks, maximum)
      assert length(limited) <= maximum
      assert limited == Enum.take(chunks, length(limited))
    end
  end

  property "context limiting preserves the longest prefix strictly below the budget" do
    check all(
            budget <- integer(0..10_000),
            contents <- list_of(string(:alphanumeric, max_length: 500), max_length: 40)
          ) do
      chunks = Enum.map(contents, &%{content: &1})

      {expected, _tokens} =
        Enum.reduce_while(chunks, {[], 0}, fn chunk, {prefix, tokens} ->
          next = tokens + TokenEstimator.estimate(Jason.encode!(chunk))

          if next < budget,
            do: {:cont, {[chunk | prefix], next}},
            else: {:halt, {prefix, tokens}}
        end)

      assert DocumentProcessor.limit_chunks(chunks, 100, budget) == Enum.reverse(expected)
    end
  end

  test "invalid token budgets are rejected and zero budget returns no chunks" do
    for budget <- [-1, 1.5, "100", :invalid] do
      assert {:error, :invalid_token_budget} = DocumentProcessor.limit_chunks([], 100, budget)
    end

    assert DocumentProcessor.limit_chunks([%{content: "hello"}], 100, 0) == []
  end

  setup do
    FTSBackend.reset_cache()
    :persistent_term.put({FTSBackend, :backend}, FTSBackend.Native)
    SystemConfigFixtures.seed_embedding_config(%{model: "test-model", dimension: "1536"})

    on_exit(fn ->
      FTSBackend.reset_cache()
    end)

    :ok
  end

  # ---------------------------------------------------------------------------
  # Test helpers
  # ---------------------------------------------------------------------------

  defp create_document(attrs \\ %{}) do
    default = %{
      source: "test-doc-#{System.unique_integer([:positive])}.md",
      content: "# Test\n\nSome content.",
      content_type: "markdown"
    }

    {:ok, doc} = Document.create(Map.merge(default, attrs))
    doc
  end

  defp stub_embedding_success(dimension \\ nil) do
    dim = dimension || embedding_dimension()

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      body =
        Jason.encode!(%{"data" => [%{"index" => 0, "embedding" => List.duplicate(0.1, dim)}]})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, body)
    end)
  end

  defp stub_embedding_failure do
    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(500, Jason.encode!(%{"error" => "Internal Server Error"}))
    end)
  end

  defp embedding_dimension do
    Application.get_env(:zaq, Zaq.Embedding.Client, [])
    |> Keyword.get(:dimension, 3584)
  end

  defp create_test_md_file(dir, filename, content) do
    path = Path.join(dir, filename)
    File.write!(path, content)
    path
  end

  defp with_image_to_text_stub(api_key, fun) when is_function(fun, 0),
    do: with_image_to_text_stub(api_key, Zaq.Ingestion.ImageToTextStepStub, fun)

  defp with_image_to_text_stub(api_key, stub_module, fun) when is_function(fun, 0) do
    original_step_module = Application.get_env(:zaq, :image_to_text_step_module)

    SystemConfigFixtures.seed_image_to_text_config(%{model: "test-model", api_key: api_key})

    try do
      Application.put_env(:zaq, :image_to_text_step_module, stub_module)
      fun.()
    after
      if is_nil(original_step_module) do
        Application.delete_env(:zaq, :image_to_text_step_module)
      else
        Application.put_env(:zaq, :image_to_text_step_module, original_step_module)
      end
    end
  end

  describe "build_metadata/1" do
    test "builds base metadata for heading chunk" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec1",
        content: "Some content",
        section_path: ["Chapter 1"],
        tokens: 10,
        metadata: %{
          section_type: :heading,
          section_level: 1,
          position: 0
        }
      }

      meta = DocumentProcessor.build_metadata(chunk)

      assert meta.section_id == "sec1"
      assert meta.section_type == :heading
      assert meta.section_level == 1
      assert meta.tokens == 10
      refute Map.has_key?(meta, :figure_title)
    end

    test "omits fields that are already columns on chunks" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec1",
        content: "Some content",
        section_path: ["Chapter 1"],
        tokens: 10,
        metadata: %{section_type: :heading, section_level: 1, position: 0}
      }

      meta = DocumentProcessor.build_metadata(chunk)

      refute Map.has_key?(meta, :document_id)
      refute Map.has_key?(meta, :chunk_index)
      refute Map.has_key?(meta, :section_path)
    end

    test "emits P|L locators from the chunker struct" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec1",
        content: "Some content",
        section_path: ["Chapter 1"],
        tokens: 10,
        metadata: %{section_type: :heading, section_level: 1, position: 0},
        start_page: 4,
        end_page: 5,
        start_line: 96,
        end_line: 133
      }

      meta = DocumentProcessor.build_metadata(chunk)

      assert meta.start == "P4|L96"
      assert Map.fetch!(meta, :end) == "P5|L133"
    end

    test "omits locator keys when the chunker struct carries no locators" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec-legacy",
        content: "Legacy content",
        section_path: ["Chapter 1"],
        tokens: 10,
        metadata: %{section_type: :heading, section_level: 1, position: 0}
      }

      meta = DocumentProcessor.build_metadata(chunk)

      refute Map.has_key?(meta, :start)
      refute Map.has_key?(meta, :end)
    end

    test "omits a locator when either of its components is missing" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec-partial",
        content: "Partial locators",
        section_path: [],
        tokens: 2,
        metadata: %{section_type: :heading, section_level: 1, position: 0},
        start_page: 4,
        start_line: nil,
        end_page: nil,
        end_line: 12
      }

      meta = DocumentProcessor.build_metadata(chunk)

      refute Map.has_key?(meta, :start)
      refute Map.has_key?(meta, :end)
    end

    test "adds figure_title for figure chunks" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec2",
        content: "Figure content",
        section_path: ["Chapter", "chart.png"],
        tokens: 5,
        metadata: %{
          section_type: :figure,
          section_level: nil,
          position: 3
        }
      }

      meta = DocumentProcessor.build_metadata(chunk)

      assert meta.figure_title == "chart.png"
      assert meta.section_type == :figure
    end

    test "supports string-key metadata from persisted chunk payloads" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec4",
        content: "Heading content",
        section_path: ["Chapter 2"],
        tokens: 7,
        metadata: %{
          "section_type" => "heading",
          "section_level" => 2,
          "position" => 12
        }
      }

      meta = DocumentProcessor.build_metadata(chunk)

      assert meta.section_type == "heading"
      assert meta.section_level == 2
      assert meta.position == 12
      refute Map.has_key?(meta, :figure_title)
    end

    test "adds figure_title when section_type is string figure" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec5",
        content: "Figure content",
        section_path: ["Chapter", "diagram.png"],
        tokens: 4,
        metadata: %{"section_type" => "figure", "section_level" => nil, "position" => 5}
      }

      meta = DocumentProcessor.build_metadata(chunk)

      assert meta.figure_title == "diagram.png"
      assert meta.section_type == "figure"
    end

    test "uses empty figure_title when section_path is empty" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec3",
        content: "Figure content",
        section_path: [],
        tokens: 3,
        metadata: %{section_type: :figure, section_level: nil, position: 1}
      }

      meta = DocumentProcessor.build_metadata(chunk)

      assert meta.figure_title == ""
    end

    test "falls back to nil metadata fields when metadata is not a map" do
      chunk = %DocumentChunker.Chunk{
        section_id: "sec-nil",
        content: "Content without metadata map.",
        section_path: ["No Metadata"],
        tokens: 3,
        metadata: nil
      }

      meta = DocumentProcessor.build_metadata(chunk)

      assert meta.section_type == nil
      assert meta.section_level == nil
      assert meta.position == nil
      refute Map.has_key?(meta, :figure_title)
    end
  end

  describe "search error/default config branches" do
    setup do
      original = Application.get_env(:zaq, Zaq.Ingestion)

      on_exit(fn ->
        if is_nil(original) do
          Application.delete_env(:zaq, Zaq.Ingestion)
        else
          Application.put_env(:zaq, Zaq.Ingestion, original)
        end
      end)

      :ok
    end

    test "similarity_search/2 returns embedding errors" do
      stub_embedding_failure()
      assert {:error, _} = DocumentProcessor.similarity_search("query")
    end

    test "similarity_search_count/1 returns embedding errors" do
      stub_embedding_failure()
      assert {:error, _} = DocumentProcessor.similarity_search_count("query")
    end

    test "query_extraction returns empty when the explicit caller budget is too small" do
      stub_embedding_success()
      doc = create_document()

      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: "Token heavy chunk content for extraction.",
        chunk_index: 1,
        section_path: ["Tiny Window"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding
      })
      |> Repo.insert!()

      assert {:ok, []} =
               DocumentProcessor.query_extraction("token heavy",
                 skip_permissions: true,
                 token_budget: 1
               )
    end
  end

  # ---------------------------------------------------------------------------
  # File conversion
  # ---------------------------------------------------------------------------

  describe "scratch conversion" do
    setup do
      stub_embedding_success()

      tmp_dir =
        Path.join(System.tmp_dir!(), "zaq_test_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      {:ok, tmp_dir: tmp_dir}
    end

    test "returns error for missing file" do
      assert {:error, _} = DocumentConversion.read_file("/nonexistent/file.md", [])
    end

    test "processes a png file through image-to-text", %{tmp_dir: tmp_dir} do
      stub_embedding_success()

      with_image_to_text_stub("test-api-key", fn ->
        path = create_test_md_file(tmp_dir, "diagram.png", "not-a-real-png")
        temporary_markdown_path = Path.join(tmp_dir, "diagram.md")

        assert {:ok, markdown} = DocumentConversion.read_file(path, [])
        assert markdown =~ "[Image: diagram.png]"
        assert markdown =~ "Detected text from diagram.png"
        assert File.exists?(temporary_markdown_path)
        assert {:ok, temporary_markdown} = File.read(temporary_markdown_path)
        assert temporary_markdown =~ "[Image: diagram.png]"

        assert Document.get_by_source("diagram.md") == nil
      end)
    end

    test "returns a descriptive error for image ingestion when API key is missing", %{
      tmp_dir: tmp_dir
    } do
      stub_embedding_success()

      with_image_to_text_stub("", fn ->
        path = create_test_md_file(tmp_dir, "missing-key.jpg", "not-a-real-jpg")
        temporary_markdown_path = Path.join(tmp_dir, "missing-key.md")

        assert {:error, reason} = DocumentConversion.read_file(path, [])
        assert is_binary(reason)
        assert String.contains?(reason, "not configured")

        refute File.exists?(temporary_markdown_path)
        assert Document.get_by_source("missing-key.jpg") == nil
        assert Document.get_by_source("missing-key.md") == nil
      end)
    end

    test "processes a jpeg file through image-to-text", %{tmp_dir: tmp_dir} do
      stub_embedding_success()

      with_image_to_text_stub("test-api-key", fn ->
        path = create_test_md_file(tmp_dir, "photo.jpeg", "not-a-real-jpeg")

        assert {:ok, markdown} = DocumentConversion.read_file(path, [])
        assert markdown =~ "[Image: photo.jpeg]"
      end)
    end

    test "processes an image with an accented filename via ascii alias", %{tmp_dir: tmp_dir} do
      stub_embedding_success()

      with_image_to_text_stub("test-api-key", fn ->
        path = create_test_md_file(tmp_dir, "résumé.png", "not-a-real-png")

        assert {:ok, markdown} = DocumentConversion.read_file(path, [])
        assert markdown =~ "[Image: résumé.png]"
        # Alias temp files must be cleaned up after processing
        assert [] == Path.wildcard(Path.join(tmp_dir, "*__zaq_tmp_*"))
      end)
    end

    test "strips null bytes from image description output", %{tmp_dir: tmp_dir} do
      stub_embedding_success()

      with_image_to_text_stub("test-api-key", Zaq.Ingestion.NullByteImageToTextStepStub, fn ->
        path = create_test_md_file(tmp_dir, "diagram.png", "bytes")

        assert {:ok, markdown} = DocumentConversion.read_file(path, [])
        refute String.contains?(markdown, <<0>>)
      end)
    end

    test "processes file containing non-UTF8 bytes", %{tmp_dir: tmp_dir} do
      # Exercises the sanitize_utf8/1 path that strips non-valid UTF-8 bytes
      content = "# Title\n\nSome content with non-utf8: " <> <<0xFF>> <> " more text."
      path = create_test_md_file(tmp_dir, "non_utf8.md", content)

      assert {:ok, markdown} = DocumentConversion.read_file(path, [])
      refute String.contains?(markdown, <<0xFF>>)
    end

    test "returns error when image-to-text output is not a map", %{tmp_dir: tmp_dir} do
      stub_embedding_success()

      with_image_to_text_stub(
        "test-api-key",
        Zaq.Ingestion.NonMapPayloadImageToTextStepStub,
        fn ->
          path = create_test_md_file(tmp_dir, "test.png", "bytes")
          assert {:error, reason} = DocumentConversion.read_file(path, [])
          assert String.contains?(reason, "missing description")
        end
      )
    end

    test "returns error when image-to-text map has multiple unrelated entries", %{
      tmp_dir: tmp_dir
    } do
      with_image_to_text_stub(
        "test-api-key",
        Zaq.Ingestion.IrrelevantPayloadImageToTextStepStub,
        fn ->
          path = create_test_md_file(tmp_dir, "missing-entry.png", "bytes")

          assert {:error, reason} = DocumentConversion.read_file(path, [])
          assert String.contains?(reason, "missing description")
        end
      )
    end

    test "returns error when image-to-text description is empty", %{tmp_dir: tmp_dir} do
      with_image_to_text_stub(
        "test-api-key",
        Zaq.Ingestion.EmptyDescriptionImageToTextStepStub,
        fn ->
          path = create_test_md_file(tmp_dir, "empty-description.png", "bytes")

          assert {:error, reason} = DocumentConversion.read_file(path, [])
          assert String.contains?(reason, "missing description")
        end
      )
    end

    test "returns error when image-to-text description is whitespace only", %{tmp_dir: tmp_dir} do
      with_image_to_text_stub(
        "test-api-key",
        Zaq.Ingestion.WhitespaceDescriptionImageToTextStepStub,
        fn ->
          path = create_test_md_file(tmp_dir, "blank-description.png", "bytes")

          assert {:error, reason} = DocumentConversion.read_file(path, [])
          assert String.contains?(reason, "missing description")
        end
      )
    end
  end

  describe "query_extraction/1" do
    test "passes embedding errors through from similarity_search_group_by" do
      stub_embedding_failure()
      assert {:error, reason} = DocumentProcessor.query_extraction("query")
      assert is_binary(reason)
      assert String.contains?(reason, "API error")
    end

    test "returns token-limited results with document and chunk context" do
      stub_embedding_success()

      doc =
        create_document(%{
          title: "Retrieval contract",
          watch_status: "watched"
        })

      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      for i <- 1..3 do
        %Chunk{}
        |> Chunk.changeset(%{
          document_id: doc.id,
          content: "Chunk #{i} with some searchable content about testing.",
          chunk_index: i,
          section_path: ["Test"],
          metadata: %{section_type: "heading", section_level: 1, position: i},
          language: "english",
          embedding: embedding
        })
        |> Repo.insert!()
      end

      assert {:ok, results} =
               DocumentProcessor.query_extraction("searchable content", skip_permissions: true)

      assert is_list(results)

      Enum.each(results, fn result ->
        assert result["title"] == "Retrieval contract"
        assert result["watch_status"] == "watched"
        assert result["inserted_at"] == DateTime.to_iso8601(doc.inserted_at)
        assert result["updated_at"] == DateTime.to_iso8601(doc.updated_at)
        assert result["metadata"]["section_type"] == "heading"
        assert result["metadata"]["section_level"] == 1
        assert result["language"] == "english"
        assert Map.has_key?(result, "content")
        assert Map.has_key?(result, "source")
        assert Map.has_key?(result, "rrf_score")
        refute Map.has_key?(result, "distance")
      end)
    end

    test "uses strict context-window boundary (equal is excluded)" do
      stub_embedding_success()
      doc = create_document(%{source: "strict-boundary.md"})

      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: "Boundary-only chunk with deterministic payload.",
        chunk_index: 1,
        section_path: ["Boundary"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding
      })
      |> Repo.insert!()

      assert {:ok, [chunk]} =
               DocumentProcessor.query_extraction("deterministic payload",
                 skip_permissions: true,
                 unbounded: true
               )

      boundary_tokens =
        chunk
        |> Jason.encode!()
        |> TokenEstimator.estimate()

      assert {:ok, []} =
               DocumentProcessor.query_extraction("deterministic payload",
                 skip_permissions: true,
                 token_budget: boundary_tokens
               )

      assert {:ok, [first | _]} =
               DocumentProcessor.query_extraction("deterministic payload",
                 skip_permissions: true,
                 token_budget: boundary_tokens + 1
               )

      assert first["content"] == "Boundary-only chunk with deterministic payload."
    end
  end

  # ---------------------------------------------------------------------------
  # similarity_search/2 (integration)
  # ---------------------------------------------------------------------------

  describe "similarity_search/2" do
    test "cosine orders collinear unnormalized vectors ahead of closer L2 vectors" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()

      for {index, values} <- [
            {1, List.duplicate(0.9, dim)},
            {2, [0.1 | List.duplicate(0.0, dim - 1)]}
          ] do
        %Chunk{}
        |> Chunk.changeset(%{
          document_id: doc.id,
          content: "vector #{index}",
          chunk_index: index,
          embedding: Pgvector.HalfVector.new(values)
        })
        |> Repo.insert!()
      end

      assert {:ok, [%{chunk: %{chunk_index: 1}, vector_distance: distance}]} =
               DocumentProcessor.similarity_search("query")

      assert distance < 0.01
    end

    test "rejects a query embedding that rounds to zero in half precision" do
      dim = embedding_dimension()

      Req.Test.stub(Zaq.Embedding.Client, fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{"data" => [%{"embedding" => List.duplicate(1.0e-10, dim)}]})
        )
      end)

      assert {:error, :zero_norm_embedding} = DocumentProcessor.similarity_search("query")
    end

    test "returns chunks within distance threshold" do
      stub_embedding_success()
      doc = create_document()

      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: "Vector search test content.",
        chunk_index: 1,
        section_path: ["Test"],
        metadata: %{},
        embedding: embedding
      })
      |> Repo.insert!()

      assert {:ok, results} = DocumentProcessor.similarity_search("search test")
      assert is_list(results)
    end

    test "query extraction applies source filters to the vector leg" do
      stub_embedding_success()

      matching_doc =
        create_document(%{
          source: "volume-a/matching.md",
          content: "Filtered vector content"
        })

      other_doc =
        create_document(%{
          source: "volume-b/other.md",
          content: "Filtered vector content"
        })

      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      for {doc, index} <- [{matching_doc, 1}, {other_doc, 2}] do
        %Chunk{}
        |> Chunk.changeset(%{
          document_id: doc.id,
          content: "Filtered vector content #{index}",
          chunk_index: index,
          section_path: ["Filtered"],
          metadata: %{},
          embedding: embedding
        })
        |> Repo.insert!()
      end

      assert {:ok, results} =
               DocumentProcessor.query_extraction("filtered vector",
                 skip_permissions: true,
                 source_filter: ["volume-a"]
               )

      assert Enum.any?(results, &(&1["source"] == "volume-a/matching.md"))
      refute Enum.any?(results, &(&1["source"] == "volume-b/other.md"))
    end

    test "only direct matches are returned with explicit neighboring chunk IDs" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()

      for {index, content, values} <- [
            {1, "target evidence", List.duplicate(0.1, dim)},
            {2, "unrelated sibling", List.duplicate(-0.1, dim)}
          ] do
        %Chunk{}
        |> Chunk.changeset(%{
          document_id: doc.id,
          content: content,
          chunk_index: index,
          section_path: ["shared"],
          embedding: Pgvector.HalfVector.new(values)
        })
        |> Repo.insert!()
      end

      assert {:ok, [direct]} =
               DocumentProcessor.query_extraction("target", skip_permissions: true)

      sibling = Chunk.get_by_index(doc.id, 2)
      assert direct["chunk_id"] == Chunk.get_by_index(doc.id, 1).id
      assert direct["previous_chunk_id"] == nil
      assert direct["next_chunk_id"] == sibling.id
      assert direct["direct_match"]
      assert "vector" in direct["retrieval_legs"]
      assert is_number(direct["vector_distance"])
      assert is_number(direct["rrf_score"])
      refute Map.has_key?(direct, "distance")
    end

    test "lexical and vector hits in one section retain separate evidence after hydration" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()

      for {index, content, value} <- [
            {1, "singularfusionkeyword evidence", -0.1},
            {2, "semantic-only passage", 0.1}
          ] do
        %Chunk{}
        |> Chunk.changeset(%{
          document_id: doc.id,
          content: content,
          chunk_index: index,
          section_path: ["Repeated heading"],
          embedding: Pgvector.HalfVector.new(List.duplicate(value, dim))
        })
        |> Repo.insert!()
      end

      assert {:ok, results} =
               DocumentProcessor.query_extraction("semantic prompt",
                 lexical_terms: ["singularfusionkeyword"],
                 skip_permissions: true,
                 unbounded: true
               )

      assert length(results) == 2
      by_index = Map.new(results, &{&1["chunk_index"], &1})
      assert by_index[1]["retrieval_legs"] == ["lexical"]
      assert by_index[1]["vector_distance"] == nil
      assert by_index[2]["retrieval_legs"] == ["vector"]
      assert is_number(by_index[2]["vector_distance"])
      assert Enum.all?(results, & &1["direct_match"])

      for result <- results do
        assert_in_delta result["rrf_score"], 0.5 / 61, 1.0e-10
        refute Map.has_key?(result, "distance")
      end
    end

    test "lexical terms search independently of the embedded semantic query" do
      stub_embedding_success()
      doc = create_document()

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: "identifier ZAQ-793",
        chunk_index: 1,
        section_path: ["reference"],
        embedding: Pgvector.HalfVector.new(List.duplicate(-0.1, embedding_dimension()))
      })
      |> Repo.insert!()

      assert {:ok, [%{"content" => "identifier ZAQ-793", "retrieval_legs" => ["lexical"]}]} =
               DocumentProcessor.query_extraction("a semantic paraphrase",
                 skip_permissions: true,
                 lexical_terms: ["ZAQ-793"]
               )
    end

    test "semantic mode never returns keyword-only evidence or invokes fusion" do
      stub_embedding_success()
      doc = create_document()

      for {index, content, value} <- [{1, "exclusivekeyword", -0.1}, {2, "vector evidence", 0.1}] do
        %Chunk{}
        |> Chunk.changeset(%{
          document_id: doc.id,
          chunk_index: index,
          content: content,
          embedding: Pgvector.HalfVector.new(List.duplicate(value, embedding_dimension()))
        })
        |> Repo.insert!()
      end

      assert {:ok, [only]} =
               DocumentProcessor.query_extraction("exclusivekeyword",
                 skip_permissions: true,
                 search_mode: :semantic
               )

      assert only["chunk_index"] == 2
      assert only["retrieval_legs"] == ["vector"]
      assert only["rrf_score"] == nil
      assert is_number(only["vector_distance"])
    end

    test "keyword mode works without a usable embedding provider and never fuses" do
      stub_embedding_failure()
      doc = create_document()

      {:ok, stored} =
        Chunk.create(%{document_id: doc.id, content: "exactkeyword", chunk_index: 1})

      assert {:ok, [only]} =
               DocumentProcessor.query_extraction("not embedded",
                 search_mode: :keyword,
                 lexical_terms: ["exactkeyword"],
                 skip_permissions: true
               )

      assert only["chunk_id"] == stored.id
      assert only["retrieval_legs"] == ["lexical"]
      assert only["vector_distance"] == nil
      assert only["rrf_score"] == nil
      assert is_number(only["bm25_score"])
    end

    test "lexical clauses after the eighth reach full-text search untruncated" do
      stub_embedding_success()
      doc = create_document()

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: "Saint-Saturnin mayor evidence",
        chunk_index: 1,
        section_path: ["reference"],
        embedding: Pgvector.HalfVector.new(List.duplicate(-0.1, embedding_dimension()))
      })
      |> Repo.insert!()

      terms = Enum.map(1..9, &"unmatched#{&1}") ++ ["  Saint-Saturnin  "]

      assert {:ok,
              [%{"content" => "Saint-Saturnin mayor evidence", "retrieval_legs" => ["lexical"]}]} =
               DocumentProcessor.query_extraction("semantic paraphrase",
                 skip_permissions: true,
                 lexical_terms: terms
               )
    end

    test "long lexical identifiers are not silently shortened before full-text search" do
      stub_embedding_success()
      doc = create_document()
      identifier = "saintsaturnin" <> String.duplicate("q", 130)

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: identifier,
        chunk_index: 1,
        section_path: ["reference"],
        embedding: Pgvector.HalfVector.new(List.duplicate(-0.1, embedding_dimension()))
      })
      |> Repo.insert!()

      assert {:ok, [%{"content" => ^identifier, "retrieval_legs" => ["lexical"]}]} =
               DocumentProcessor.query_extraction("semantic paraphrase",
                 skip_permissions: true,
                 lexical_terms: [identifier]
               )
    end
  end

  # ---------------------------------------------------------------------------
  # similarity_search_count/1 (integration)
  # ---------------------------------------------------------------------------

  describe "similarity_search_count/1" do
    test "returns integer count" do
      stub_embedding_success()
      doc = create_document()

      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: "Countable content for hybrid search.",
        chunk_index: 1,
        section_path: [],
        metadata: %{},
        embedding: embedding
      })
      |> Repo.insert!()

      assert {:ok, count} =
               DocumentProcessor.similarity_search_count("countable content")

      assert is_integer(count)
      assert count >= 0
    end
  end

  # ---------------------------------------------------------------------------

  test "query_extraction/2 returns empty list when no matching sections exist" do
    stub_embedding_success()
    assert {:ok, []} = DocumentProcessor.query_extraction("no indexed content here")
  end

  describe "query_extraction/2 permission filter" do
    setup do
      stub_embedding_success()

      doc = create_document(%{source: "perm-filter-doc-#{System.unique_integer([:positive])}.md"})

      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: "Restricted access content for RBAC test.",
        chunk_index: 1,
        section_path: ["Restricted"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding
      })
      |> Repo.insert!()

      %{doc: doc}
    end

    test "skip_permissions: true returns all chunks regardless of person_id", %{doc: doc} do
      unique = System.unique_integer([:positive])

      {:ok, person} =
        People.create_person(%{
          "full_name" => "SkipFilter #{unique}",
          "email" => "skip#{unique}@test.com"
        })

      # No permission set for this person, but skip_permissions bypasses filter
      {:ok, results} =
        DocumentProcessor.query_extraction("Restricted access content",
          person_id: person.id,
          team_ids: [],
          skip_permissions: true
        )

      # Result should not be redacted — all chunks returned as-is
      assert Enum.any?(results, &(&1["document_id"] == doc.id))
    end

    test "person with access can retrieve document content", %{doc: doc} do
      unique = System.unique_integer([:positive])

      {:ok, person} =
        People.create_person(%{
          "full_name" => "Accessor #{unique}",
          "email" => "accessor#{unique}@test.com"
        })

      {:ok, _} = Ingestion.set_document_permission(doc.id, :person, person.id, ["read"])

      {:ok, results} =
        DocumentProcessor.query_extraction("Restricted access content",
          person_id: person.id,
          team_ids: []
        )

      assert is_list(results)
    end

    test "person without permission sees redacted content", %{doc: doc} do
      unique = System.unique_integer([:positive])

      {:ok, person} =
        People.create_person(%{
          "full_name" => "Denied #{unique}",
          "email" => "denied#{unique}@test.com"
        })

      # Add a permission for a different person so the doc has at least one permission
      # (if no permissions exist, all are accessible by default)
      {:ok, other_person} =
        People.create_person(%{
          "full_name" => "Other #{unique}",
          "email" => "other#{unique}@test.com"
        })

      {:ok, _} = Ingestion.set_document_permission(doc.id, :person, other_person.id, ["read"])

      {:ok, results} =
        DocumentProcessor.query_extraction("Restricted access content",
          person_id: person.id,
          team_ids: []
        )

      restricted = Enum.filter(results, &(&1["document_id"] == doc.id))
      assert restricted != []

      protected_fields = ~w(title watch_status inserted_at updated_at metadata language)

      assert Enum.all?(restricted, fn chunk ->
               chunk["content"] == "You don't have access to this chunk." and
                 Enum.all?(protected_fields, &(not Map.has_key?(chunk, &1)))
             end)
    end

    test "person with direct permission sees real content", %{doc: doc} do
      unique = System.unique_integer([:positive])

      {:ok, person} =
        People.create_person(%{
          "full_name" => "Allowed #{unique}",
          "email" => "allowed#{unique}@test.com"
        })

      {:ok, _} = Ingestion.set_document_permission(doc.id, :person, person.id, ["read"])

      {:ok, results} =
        DocumentProcessor.query_extraction("Restricted access content",
          person_id: person.id,
          team_ids: []
        )

      my_chunks = Enum.filter(results, &(&1["document_id"] == doc.id))

      if my_chunks != [] do
        refute Enum.all?(my_chunks, &(&1["content"] == "You don't have access to this chunk."))
      end
    end

    test "all chunks from denied doc are redacted when doc has a permission for another person",
         %{doc: doc} do
      unique = System.unique_integer([:positive])

      {:ok, person} =
        People.create_person(%{
          "full_name" => "NoPerm #{unique}",
          "email" => "noperm#{unique}@test.com"
        })

      {:ok, other} =
        People.create_person(%{
          "full_name" => "Owner #{unique}",
          "email" => "owner#{unique}@test.com"
        })

      {:ok, _} = Ingestion.set_document_permission(doc.id, :person, other.id, ["read"])

      {:ok, results} =
        DocumentProcessor.query_extraction("Restricted access content",
          person_id: person.id,
          team_ids: []
        )

      restricted = Enum.filter(results, &(&1["document_id"] == doc.id))

      if restricted != [] do
        assert Enum.all?(
                 restricted,
                 &(&1["content"] == DocumentProcessor.access_denied_message())
               )
      end
    end

    test "chunks from multiple docs are independently filtered", %{doc: doc} do
      unique = System.unique_integer([:positive])
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      other_doc =
        create_document(%{source: "perm-filter-other-#{unique}.md"})

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: other_doc.id,
        content: "Permitted doc content for mixed test.",
        chunk_index: 1,
        section_path: ["Permitted"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding
      })
      |> Repo.insert!()

      {:ok, person} =
        People.create_person(%{
          "full_name" => "Mixed #{unique}",
          "email" => "mixed#{unique}@test.com"
        })

      {:ok, owner} =
        People.create_person(%{
          "full_name" => "DeniedOwner #{unique}",
          "email" => "do#{unique}@test.com"
        })

      # person has access to other_doc but not doc
      {:ok, _} = Ingestion.set_document_permission(other_doc.id, :person, person.id, ["read"])
      {:ok, _} = Ingestion.set_document_permission(doc.id, :person, owner.id, ["read"])

      {:ok, results} =
        DocumentProcessor.query_extraction("content",
          person_id: person.id,
          team_ids: []
        )

      denied_chunks = Enum.filter(results, &(&1["document_id"] == doc.id))
      allowed_chunks = Enum.filter(results, &(&1["document_id"] == other_doc.id))

      if denied_chunks != [] do
        assert Enum.all?(
                 denied_chunks,
                 &(&1["content"] == DocumentProcessor.access_denied_message())
               )
      end

      if allowed_chunks != [] do
        refute Enum.all?(
                 allowed_chunks,
                 &(&1["content"] == DocumentProcessor.access_denied_message())
               )
      end
    end
  end

  # ---------------------------------------------------------------------------
  # bm25_search_group_by/2
  # ---------------------------------------------------------------------------

  describe "bm25_search_group_by/2" do
    @tag :integration
    test "returns grouped map matching similarity_search_group_by/1 shape" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: String.duplicate("the quick brown fox jumps over the lazy dog ", 5),
        chunk_index: 1,
        section_path: ["English"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding,
        language: "english"
      })
      |> Repo.insert!()

      {:ok, result} = DocumentProcessor.bm25_search_group_by("fox jumps", 10)

      assert is_map(result)

      Enum.each(result, fn {doc_id, paths} ->
        assert is_integer(doc_id) or is_binary(doc_id)
        assert is_map(paths)

        Enum.each(paths, fn {path, items} ->
          assert is_list(path)
          assert is_list(items)

          Enum.each(items, fn item ->
            assert Map.has_key?(item, :document_id)
            assert Map.has_key?(item, :section_path)
            assert Map.has_key?(item, :bm25_score)
          end)
        end)
      end)
    end

    @tag :integration
    test "searches English and simple chunks with their matching text-search configurations" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      for {content, language, index} <- [
            {String.duplicate("the quick brown fox jumps over the lazy dog ", 5), "english", 1},
            {String.duplicate("unknown language content words words words words ", 5), "simple",
             2}
          ] do
        %Chunk{}
        |> Chunk.changeset(%{
          document_id: doc.id,
          content: content,
          chunk_index: index,
          section_path: ["Sec#{index}"],
          metadata: %{section_type: :heading, section_level: 1, position: index},
          embedding: embedding,
          language: language
        })
        |> Repo.insert!()
      end

      assert {:ok, results} = DocumentProcessor.bm25_search_group_by("fox", 10)
      assert map_size(results) >= 1

      assert {:ok, results2} =
               DocumentProcessor.bm25_search_group_by("content words", 10, [], "simple")

      assert map_size(results2) >= 1
      assert Map.has_key?(results2, doc.id)
    end
  end

  # ---------------------------------------------------------------------------
  # rrf_merge/2
  # ---------------------------------------------------------------------------

  describe "rrf_merge/2" do
    test "distinct chunks in the same section never receive each other's lexical/vector contributions" do
      bm25 = %{
        1 => %{
          [] => [%{document_id: 1, section_path: [], chunk_index: 1, bm25_score: 3.0}]
        }
      }

      vector = %{
        1 => %{
          [] => [%{document_id: 1, section_path: [], chunk_index: 2, vector_distance: 0.1}]
        }
      }

      assert {:ok, %{1 => %{[] => items}}} = DocumentProcessor.rrf_merge(bm25, vector)
      assert length(items) == 2
      assert Enum.map(items, & &1.chunk_index) == [1, 2]

      for item <- items do
        assert_in_delta item.rrf_score, 0.5 / 61, 1.0e-10
      end

      assert hd(items).lexical_match
      assert hd(items).vector_distance == nil
      refute List.last(items).lexical_match
      assert List.last(items).vector_distance == 0.1
    end

    test "a chunk matching both legs gets both contributions without boosting its siblings" do
      bm25 = %{
        1 => %{
          ["Shared"] => [
            %{document_id: 1, section_path: ["Shared"], chunk_index: 2, bm25_score: 10.0},
            %{document_id: 1, section_path: ["Shared"], chunk_index: 1, bm25_score: 5.0}
          ]
        }
      }

      vector = %{
        1 => %{
          ["Shared"] => [
            %{document_id: 1, section_path: ["Shared"], chunk_index: 1, vector_distance: 0.1}
          ]
        }
      }

      {:ok, %{1 => %{["Shared"] => items}}} = DocumentProcessor.rrf_merge(bm25, vector)
      by_index = Map.new(items, &{&1.chunk_index, &1})

      assert_in_delta by_index[1].rrf_score, 0.5 / 62 + 0.5 / 61, 1.0e-10
      assert_in_delta by_index[2].rrf_score, 0.5 / 61, 1.0e-10
    end

    test "different documents with identical chunk indexes and empty paths remain separate" do
      bm25 = %{
        1 => %{[] => [%{document_id: 1, section_path: [], chunk_index: 1, bm25_score: 2.0}]}
      }

      vector = %{
        2 => %{[] => [%{document_id: 2, section_path: [], chunk_index: 1, vector_distance: 0.2}]}
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, vector)
      assert_in_delta hd(merged[1][[]]).rrf_score, 0.5 / 61, 1.0e-10
      assert_in_delta hd(merged[2][[]]).rrf_score, 0.5 / 61, 1.0e-10
    end

    property "candidate order and duplicates cannot change chunk-level fusion" do
      check all(
              scores <-
                StreamData.list_of(StreamData.integer(1..100), min_length: 1, max_length: 10)
            ) do
        candidates =
          scores
          |> Enum.with_index(1)
          |> Enum.map(fn {score, index} ->
            %{document_id: 1, section_path: [], chunk_index: index, bm25_score: score}
          end)

        grouped = %{1 => %{[] => candidates}}
        reordered = %{1 => %{[] => Enum.reverse(candidates) ++ candidates}}

        assert DocumentProcessor.rrf_merge(grouped, %{}) ==
                 DocumentProcessor.rrf_merge(reordered, %{})
      end
    end

    test "duplicate candidates use the best measurement and count only once per leg" do
      lexical = %{
        1 => %{
          [] => [
            %{document_id: 1, section_path: [], chunk_index: 1, bm25_score: 1.0},
            %{document_id: 1, section_path: [], chunk_index: 1, bm25_score: 9.0},
            %{document_id: 1, section_path: [], chunk_index: 2, bm25_score: 5.0}
          ]
        }
      }

      vector = %{
        1 => %{
          [] => [
            %{document_id: 1, section_path: [], chunk_index: 1, vector_distance: 0.3},
            %{document_id: 1, section_path: [], chunk_index: 1, vector_distance: 0.1}
          ]
        }
      }

      {:ok, %{1 => %{[] => items}}} = DocumentProcessor.rrf_merge(lexical, vector)
      assert length(items) == 2
      by_index = Map.new(items, &{&1.chunk_index, &1})
      assert_in_delta by_index[1].rrf_score, 1 / 61, 1.0e-10
      assert by_index[1].vector_distance == 0.1
      assert_in_delta by_index[2].rrf_score, 0.5 / 62, 1.0e-10
    end

    test "section in both legs has boosted score" do
      bm25 = %{
        1 => %{
          ["Section"] => [
            %{document_id: 1, section_path: ["Section"], chunk_index: 1, bm25_score: -0.5}
          ]
        }
      }

      vector = %{
        1 => %{
          ["Section"] => [
            %{document_id: 1, section_path: ["Section"], chunk_index: 1, vector_distance: 0.1}
          ]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, vector)

      assert Map.has_key?(merged, 1)
      [item] = merged[1][["Section"]]
      assert Map.has_key?(item, :rrf_score)

      # Both legs contribute — score > single-leg score (0.5 * 1/61 ≈ 0.0082)
      assert item.rrf_score > 0.5 * (1 / 61)
    end

    test "section in BM25 leg only — scored from BM25 rank alone" do
      bm25 = %{
        1 => %{
          ["BM25Only"] => [
            %{document_id: 1, section_path: ["BM25Only"], chunk_index: 1, bm25_score: -0.5}
          ]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, %{})

      assert Map.has_key?(merged, 1)
      [item] = merged[1][["BM25Only"]]
      # Default weights: 0.5 * 1/(60 + 1)
      expected = 0.5 * (1 / 61)
      assert_in_delta item.rrf_score, expected, 0.0001
    end

    test "section in vector leg only — scored from vector rank alone" do
      vector = %{
        1 => %{
          ["VecOnly"] => [
            %{document_id: 1, section_path: ["VecOnly"], chunk_index: 1, vector_distance: 0.1}
          ]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(%{}, vector)

      assert Map.has_key?(merged, 1)
      [item] = merged[1][["VecOnly"]]
      expected = 0.5 * (1 / 61)
      assert_in_delta item.rrf_score, expected, 0.0001
    end

    test "both legs empty returns empty map" do
      assert {:ok, %{}} = DocumentProcessor.rrf_merge(%{}, %{})
    end

    test "empty section result lists are ignored during ranking" do
      bm25 = %{1 => %{["Empty"] => []}}

      vector = %{
        2 => %{
          ["Vector"] => [
            %{document_id: 2, section_path: ["Vector"], chunk_index: 1, vector_distance: 0.2}
          ]
        }
      }

      assert {:ok, merged} = DocumentProcessor.rrf_merge(bm25, vector)
      refute Map.has_key?(merged, 1)
      assert Map.has_key?(merged, 2)
    end

    test "empty section result lists are ignored" do
      bm25 = %{
        1 => %{
          ["Empty"] => [],
          ["Present"] => [
            %{document_id: 1, section_path: ["Present"], chunk_index: 1, bm25_score: 1.0}
          ]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, %{})

      assert Map.has_key?(merged[1], ["Present"])
      refute Map.has_key?(merged[1], ["Empty"])
    end

    test "section present in both legs scores higher than section in one leg only" do
      bm25 = %{
        1 => %{
          ["Both"] => [
            %{document_id: 1, section_path: ["Both"], chunk_index: 1, bm25_score: -0.3}
          ],
          ["BM25Only"] => [
            %{document_id: 1, section_path: ["BM25Only"], chunk_index: 2, bm25_score: -0.9}
          ]
        }
      }

      vector = %{
        1 => %{
          ["Both"] => [
            %{document_id: 1, section_path: ["Both"], chunk_index: 1, vector_distance: 0.1}
          ]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, vector)

      both_score = hd(merged[1][["Both"]]).rrf_score
      bm25_only_score = hd(merged[1][["BM25Only"]]).rrf_score

      assert both_score > bm25_only_score
    end

    test "all {doc_id, section_path} pairs from both legs appear in output" do
      bm25 = %{
        1 => %{
          ["A"] => [%{document_id: 1, section_path: ["A"], chunk_index: 1, bm25_score: -0.1}]
        }
      }

      vector = %{
        2 => %{
          ["B"] => [%{document_id: 2, section_path: ["B"], chunk_index: 1, vector_distance: 0.2}]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, vector)

      assert Map.has_key?(merged, 1)
      assert Map.has_key?(merged, 2)
      assert Map.has_key?(merged[1], ["A"])
      assert Map.has_key?(merged[2], ["B"])
    end
  end

  # ---------------------------------------------------------------------------
  # similarity_search_count/1 uses BM25 partial index
  # ---------------------------------------------------------------------------

  describe "similarity_search_count/1 with BM25" do
    @tag :integration
    test "FTS leg uses BM25 partial index instead of tsvector" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: String.duplicate("the quick brown fox jumps over the lazy dog ", 5),
        chunk_index: 1,
        section_path: ["FTS"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding,
        language: "english"
      })
      |> Repo.insert!()

      assert {:ok, count} = DocumentProcessor.similarity_search_count("fox jumps")
      assert is_integer(count)
      assert count >= 1
    end
  end

  # ---------------------------------------------------------------------------
  # query_extraction/2 integration (BM25 + vector parallel fusion)
  # ---------------------------------------------------------------------------

  describe "query_extraction/2 BM25 integration" do
    @tag :integration
    test "both BM25 and vector legs are called and results are fused" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: String.duplicate("the quick brown fox jumps over the lazy dog paragraph ", 5),
        chunk_index: 1,
        section_path: ["Fusion"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding,
        language: "english"
      })
      |> Repo.insert!()

      assert {:ok, results} = DocumentProcessor.query_extraction("fox jumps")
      assert is_list(results)
      assert results != []
    end

    test "use_bm25 = false falls back to vector-only path" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: String.duplicate("the quick brown fox jumps over the lazy dog ", 5),
        chunk_index: 1,
        section_path: ["VecOnly"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding
      })
      |> Repo.insert!()

      original = Application.get_env(:zaq, Zaq.Ingestion)
      Application.put_env(:zaq, Zaq.Ingestion, use_bm25: false)

      on_exit(fn ->
        if is_nil(original),
          do: Application.delete_env(:zaq, Zaq.Ingestion),
          else: Application.put_env(:zaq, Zaq.Ingestion, original)
      end)

      assert {:ok, results} =
               DocumentProcessor.query_extraction("fox jumps", skip_permissions: true)

      assert is_list(results)
    end

    @tag :integration
    test "multilingual corpus — French query surfaces French chunks via BM25" do
      stub_embedding_success()

      doc = create_document()
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      # English chunk
      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: String.duplicate("the quick brown fox jumps over the lazy dog ", 5),
        chunk_index: 1,
        section_path: ["English"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding,
        language: "english"
      })
      |> Repo.insert!()

      # French chunk
      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content:
          String.duplicate(
            "le renard brun rapide saute par dessus le chien paresseux dans le jardin ",
            4
          ),
        chunk_index: 2,
        section_path: ["French"],
        metadata: %{section_type: :heading, section_level: 1, position: 2},
        embedding: embedding,
        language: "french"
      })
      |> Repo.insert!()

      {:ok, results} = DocumentProcessor.query_extraction("renard saute chien")

      # At least the French chunk should surface
      assert results != []
    end

    @tag :integration
    test "language-filtered hybrid search hydrates only chunks in the selected language" do
      stub_embedding_success()
      doc = create_document()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, embedding_dimension()))

      for {index, language, content} <- [
            {1, "french", "Les voitures rouges traversent la ville"},
            {2, "english", "The red cars cross the city"}
          ] do
        %Chunk{}
        |> Chunk.changeset(%{
          document_id: doc.id,
          chunk_index: index,
          section_path: ["Shared section"],
          language: language,
          content: content,
          embedding: embedding
        })
        |> Repo.insert!()
      end

      assert {:ok, results} =
               DocumentProcessor.query_extraction("voitures rouges",
                 skip_permissions: true,
                 language: "french"
               )

      assert results != []
      assert Enum.all?(results, &(&1["language"] == "french"))
      refute Enum.any?(results, &String.contains?(&1["content"], "red cars"))
    end
  end

  # ---------------------------------------------------------------------------
  # Retrieval quality regression
  # ---------------------------------------------------------------------------

  describe "retrieval quality regression (BM25+vector vs vector-only)" do
    @tag :integration
    test "BM25+vector fused scores are ≥ vector-only for keyword-heavy queries" do
      stub_embedding_success()

      doc = create_document()
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      # Keyword-heavy English chunk
      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content:
          String.duplicate(
            "Elixir Phoenix LiveView OTP GenServer supervisor process concurrency ",
            5
          ),
        chunk_index: 1,
        section_path: ["Tech"],
        metadata: %{section_type: :heading, section_level: 1, position: 1},
        embedding: embedding,
        language: "english"
      })
      |> Repo.insert!()

      # Vector-only path (use_bm25: false)
      original = Application.get_env(:zaq, Zaq.Ingestion)
      Application.put_env(:zaq, Zaq.Ingestion, use_bm25: false)
      {:ok, vector_results} = DocumentProcessor.query_extraction("Elixir Phoenix GenServer")
      Application.put_env(:zaq, Zaq.Ingestion, use_bm25: true)

      on_exit(fn ->
        if is_nil(original),
          do: Application.delete_env(:zaq, Zaq.Ingestion),
          else: Application.put_env(:zaq, Zaq.Ingestion, original)
      end)

      # BM25+vector path
      {:ok, fused_results} = DocumentProcessor.query_extraction("Elixir Phoenix GenServer")

      # Fused results should return at least as many results as vector-only
      assert length(fused_results) >= length(vector_results)
    end
  end

  # ---------------------------------------------------------------------------
  # rrf_merge/2 — positive BM25 scores
  # ---------------------------------------------------------------------------

  describe "rrf_merge/2 with positive BM25 scores (ParadeDB)" do
    test "higher positive BM25 score ranks first" do
      bm25 = %{
        1 => %{
          ["High"] => [%{document_id: 1, section_path: ["High"], chunk_index: 1, bm25_score: 9.5}],
          ["Low"] => [%{document_id: 1, section_path: ["Low"], chunk_index: 2, bm25_score: 1.0}]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, %{})

      high_score = hd(merged[1][["High"]]).rrf_score
      low_score = hd(merged[1][["Low"]]).rrf_score

      # Rank 1 (high score) produces 1/(60+1); rank 2 (low score) produces 1/(60+2)
      assert high_score > low_score
    end

    test "both legs with positive BM25 score score higher than vector-only" do
      bm25 = %{
        1 => %{
          ["Sec"] => [%{document_id: 1, section_path: ["Sec"], chunk_index: 1, bm25_score: 5.0}]
        }
      }

      vector = %{
        1 => %{
          ["Sec"] => [
            %{document_id: 1, section_path: ["Sec"], chunk_index: 1, vector_distance: 0.15}
          ]
        }
      }

      {:ok, both} = DocumentProcessor.rrf_merge(bm25, vector)
      {:ok, vec_only} = DocumentProcessor.rrf_merge(%{}, vector)

      both_score = hd(both[1][["Sec"]]).rrf_score
      vec_score = hd(vec_only[1][["Sec"]]).rrf_score

      assert both_score > vec_score
    end

    test "multiple sections ranked correctly when BM25 scores are positive" do
      bm25 = %{
        1 => %{
          ["A"] => [%{document_id: 1, section_path: ["A"], chunk_index: 1, bm25_score: 10.0}],
          ["B"] => [%{document_id: 1, section_path: ["B"], chunk_index: 2, bm25_score: 5.0}],
          ["C"] => [%{document_id: 1, section_path: ["C"], chunk_index: 3, bm25_score: 1.0}]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, %{})

      score_a = hd(merged[1][["A"]]).rrf_score
      score_b = hd(merged[1][["B"]]).rrf_score
      score_c = hd(merged[1][["C"]]).rrf_score

      assert score_a > score_b
      assert score_b > score_c
    end

    test "section missing bm25_score key defaults to 0.0 in ranking" do
      # When score_key is missing, Map.get returns 0.0 — section lands at bottom of rank
      bm25 = %{
        1 => %{
          ["NoScore"] => [%{document_id: 1, section_path: ["NoScore"], chunk_index: 1}],
          ["Scored"] => [
            %{document_id: 1, section_path: ["Scored"], chunk_index: 2, bm25_score: 2.0}
          ]
        }
      }

      {:ok, merged} = DocumentProcessor.rrf_merge(bm25, %{})

      scored_score = hd(merged[1][["Scored"]]).rrf_score
      no_score_score = hd(merged[1][["NoScore"]]).rrf_score

      # "Scored" (bm25_score=2.0) ranks 1st; "NoScore" (0.0) ranks 2nd
      assert scored_score > no_score_score
    end
  end

  # ---------------------------------------------------------------------------
  # similarity_search_count/1 — use_bm25: false path
  # ---------------------------------------------------------------------------

  describe "similarity_search_count/1 with use_bm25: false" do
    setup do
      original = Application.get_env(:zaq, Zaq.Ingestion)

      on_exit(fn ->
        if is_nil(original),
          do: Application.delete_env(:zaq, Zaq.Ingestion),
          else: Application.put_env(:zaq, Zaq.Ingestion, original)
      end)

      Application.put_env(:zaq, Zaq.Ingestion, use_bm25: false)
      :ok
    end

    test "falls back to tsvector FTS and returns an integer count" do
      stub_embedding_success()
      doc = create_document()
      dim = embedding_dimension()
      embedding = Pgvector.HalfVector.new(List.duplicate(0.1, dim))

      %Chunk{}
      |> Chunk.changeset(%{
        document_id: doc.id,
        content: "searchable tsvector fallback content for the test",
        chunk_index: 1,
        section_path: [],
        metadata: %{},
        embedding: embedding
      })
      |> Repo.insert!()

      assert {:ok, count} = DocumentProcessor.similarity_search_count("searchable tsvector")
      assert is_integer(count)
      assert count >= 0
    end

    test "returns embedding errors in use_bm25: false path" do
      stub_embedding_failure()
      assert {:error, _} = DocumentProcessor.similarity_search_count("any query")
    end
  end

  describe "access_denied_message/0" do
    test "returns a non-empty binary string" do
      msg = DocumentProcessor.access_denied_message()
      assert is_binary(msg)
      assert msg != ""
    end

    test "returns consistent value across calls" do
      assert DocumentProcessor.access_denied_message() ==
               DocumentProcessor.access_denied_message()
    end
  end

  # ---------------------------------------------------------------------------
  # CSV conversion edge cases
  # ---------------------------------------------------------------------------

  describe "CSV markdown table generation edge cases" do
    setup do
      stub_embedding_success()

      tmp_dir =
        Path.join(System.tmp_dir!(), "zaq_csv_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      {:ok, tmp_dir: tmp_dir}
    end

    test "header-only CSV produces table with header row and separator but no data rows", %{
      tmp_dir: tmp_dir
    } do
      csv_path = create_test_md_file(tmp_dir, "header_only.csv", "col_a,col_b\n")

      assert {:ok, markdown} = DocumentConversion.read_file(csv_path, [])
      assert markdown =~ "| col_a | col_b |"
      assert markdown =~ "| --- |"
      # No data rows
      refute markdown =~ "| --- | --- |\n|"
    end

    test "empty CSV (no rows) produces empty document content", %{tmp_dir: tmp_dir} do
      csv_path = create_test_md_file(tmp_dir, "empty.csv", "")

      assert {:ok, ""} = DocumentConversion.read_file(csv_path, [])
    end

    test "CSV cells with pipe characters are rendered as-is in markdown", %{tmp_dir: tmp_dir} do
      csv_path =
        create_test_md_file(tmp_dir, "pipes.csv", "name,value\n\"a|b\",\"c|d\"\n")

      assert {:ok, markdown} = DocumentConversion.read_file(csv_path, [])
      assert markdown =~ "a|b"
      assert markdown =~ "c|d"
    end
  end

  # ---------------------------------------------------------------------------
  # Image Markdown line handling
  # ---------------------------------------------------------------------------

  describe "build_image_markdown multi-line description" do
    setup do
      stub_embedding_success()

      tmp_dir =
        Path.join(System.tmp_dir!(), "zaq_imgmd_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf!(tmp_dir) end)

      {:ok, tmp_dir: tmp_dir}
    end

    test "each line of a multi-line image description is blockquoted", %{tmp_dir: tmp_dir} do
      with_image_to_text_stub(
        "test-api-key",
        Zaq.Ingestion.MultiLineImageToTextStepStub,
        fn ->
          path = create_test_md_file(tmp_dir, "multi.png", "bytes")

          assert {:ok, markdown} = DocumentConversion.read_file(path, [])

          assert markdown =~ "> **[Image: multi.png]**"
          # Each line should be prefixed with "> "
          lines = String.split(markdown, "\n", trim: true)
          content_lines = Enum.reject(lines, &(&1 == "> **[Image: multi.png]**"))

          assert Enum.all?(content_lines, fn line ->
                   String.starts_with?(line, ">") or line == ""
                 end)
        end
      )
    end

    test "blank image description lines are rendered as empty blockquote lines", %{
      tmp_dir: tmp_dir
    } do
      with_image_to_text_stub(
        "test-api-key",
        Zaq.Ingestion.BlankLineImageToTextStepStub,
        fn ->
          path = create_test_md_file(tmp_dir, "blank-line.png", "bytes")

          assert {:ok, markdown} = DocumentConversion.read_file(path, [])
          assert markdown =~ "> Line one\n>\n> Line three"
        end
      )
    end
  end

  # ---------------------------------------------------------------------------
  # sanitize_fts_query/1 — property tests
  # ---------------------------------------------------------------------------

  # sanitize_fts_query/1 delegates to the active FTS backend's sanitizer
  # (FTSBackend.impl().sanitize_query/1), so its exact output is
  # backend-specific — ParadeDB strips punctuation to letters/digits/dots while
  # Native preserves it for websearch_to_tsquery. The per-backend contracts are
  # tested directly in fts_backend_test.exs; here we only assert the invariants
  # that must hold regardless of which backend is active.
  describe "sanitize_fts_query/1" do
    property "never raises on any binary input" do
      check all(input <- StreamData.binary()) do
        # Must not raise even on raw non-UTF-8 bytes; the function guards with a Unicode regex
        assert is_binary(DocumentProcessor.sanitize_fts_query(input))
      end
    end

    property "output has no consecutive whitespace" do
      check all(input <- StreamData.string(:printable)) do
        result = DocumentProcessor.sanitize_fts_query(input)
        refute String.match?(result, ~r/\s{2,}/)
      end
    end

    property "output is always trimmed" do
      check all(input <- StreamData.string(:printable)) do
        result = DocumentProcessor.sanitize_fts_query(input)
        assert result == String.trim(result)
      end
    end

    property "idempotent: sanitizing twice gives the same result" do
      check all(input <- StreamData.string(:printable)) do
        once = DocumentProcessor.sanitize_fts_query(input)
        twice = DocumentProcessor.sanitize_fts_query(once)
        assert once == twice
      end
    end

    test "unicode whitespace variants are collapsed to plain space" do
      # U+2004 THREE-PER-EM SPACE, U+00A0 NO-BREAK SPACE, U+3000 IDEOGRAPHIC SPACE
      assert DocumentProcessor.sanitize_fts_query("hello world") == "hello world"
      assert DocumentProcessor.sanitize_fts_query("hello world") == "hello world"
      assert DocumentProcessor.sanitize_fts_query("hello　world") == "hello world"
    end

    test "NFC combining chars are normalized before filtering" do
      # e + combining acute accent (U+0301) normalizes to é (single codepoint), still a letter
      combining = "café"
      result = DocumentProcessor.sanitize_fts_query(combining)
      assert result == "café"
    end

    test "output is truncated at 512 graphemes" do
      long = String.duplicate("a", 600)
      result = DocumentProcessor.sanitize_fts_query(long)
      assert String.length(result) == 512
    end

    test "empty string returns empty string" do
      assert DocumentProcessor.sanitize_fts_query("") == ""
    end
  end

  # ---------------------------------------------------------------------------
  # Chunk content fidelity vs source document (text.txt repro)
  #
  # Verifies that the content stored across all chunks reproduces the source
  # document — every heading and body line survives ingestion unchanged.
  # ---------------------------------------------------------------------------

  describe "chunk content fidelity vs source document" do
    @doc_lines [
      "### Cluster Kubernetes",
      "Je ne vais mettre ici que les informations qui ne sont pas accessible via l'interface d'admin de Scaleway",
      "",
      "Nom: k8s-ingestion",
      "#### PVCs",
      "- zaq-os-storage - type retain",
      "",
      "#### Workloads",
      "-  zaq-os",
      "- crawl-ed-deployment (via UI)",
      "- langfuse, langfuse-worker, chatvote-backend (@adelib ceux-la viennent de toi ? sont-ils exploités ?)",
      "",
      "#### Services",
      "- zaq-os",
      "- crawl-ed-deployment",
      "- plusieurs services pour qdrant et langfuse ?",
      "",
      "#### Ingress",
      "",
      "J'ai installé traefik (nginx-ingress controller a été deprecié en mars 2026)",
      "IP du load balancer: `10.0.0.42`"
    ]

    # The real headings that must survive ingestion to stay searchable.
    @source_headings ["Cluster Kubernetes", "PVCs", "Workloads", "Services", "Ingress"]

    # Body terms that should always survive regardless of titling.
    @source_body [
      "k8s-ingestion",
      "zaq-os-storage",
      "crawl-ed-deployment",
      "qdrant",
      "traefik",
      "load balancer",
      "10.0.0.42"
    ]

    defp source_text, do: Enum.join(@doc_lines, "\n")

    defp combined_chunk_content(chunks) do
      Enum.map_join(chunks, "\n", & &1.content)
    end

    defp missing(combined, needles) do
      Enum.reject(needles, &String.contains?(combined, &1))
    end

    test "CONTROL: pure chunker (no title generation) preserves every heading and body line" do
      chunks =
        source_text()
        |> DocumentChunker.parse_layout()
        |> DocumentChunker.chunk_sections()

      combined = combined_chunk_content(chunks)

      assert missing(combined, @source_headings) == [],
             "pure chunker dropped headings: #{inspect(missing(combined, @source_headings))}"

      assert missing(combined, @source_body) == [],
             "pure chunker dropped body: #{inspect(missing(combined, @source_body))}"
    end
  end

  # ---------------------------------------------------------------------------
  # Upstream retrieval of headings
  #
  # Proves that heading terms are retrievable through the real search path on
  # BOTH FTS backends. "PVCs", "Ingress", etc. appear ONLY in headings of the
  # repro doc — never in body — so a BM25 hit can only come from the heading
  # surviving in `content`.
  # ---------------------------------------------------------------------------

  describe "upstream retrieval of headings (regression)" do
    defp ingest_repro_doc do
      job = IndexingFixtures.queue_download!("headings.md", source_text())
      {:ok, document, %{status: "completed"}} = IndexingFixtures.complete!(job)
      document
    end

    defp paths_for_doc(grouped, doc_id) do
      grouped
      |> Map.get(doc_id, %{})
      |> Map.keys()
    end

    @tag :integration
    test "native BM25 retrieves a chunk by a heading-only term (PVCs)" do
      stub_embedding_success()

      doc = ingest_repro_doc()

      {:ok, grouped} = DocumentProcessor.bm25_search_group_by("PVCs", 20, [])

      section_paths = paths_for_doc(grouped, doc.id)

      assert Enum.any?(section_paths, &("PVCs" in &1)),
             "native BM25 did not retrieve the 'PVCs' heading; got: #{inspect(section_paths)}"
    end

    @tag :integration
    test "query_extraction surfaces the original heading (not the title) in content" do
      stub_embedding_success()

      ingest_repro_doc()

      {:ok, results} =
        DocumentProcessor.query_extraction("Ingress traefik", skip_permissions: true)

      combined = Enum.map_join(results, "\n", & &1["content"])

      # The answering LLM + citations must see the real heading text.
      assert String.contains?(combined, "Ingress")
    end

    @tag :paradedb
    test "ParadeDB BM25 retrieves a chunk by a heading-only term (parity with native)" do
      stub_embedding_success()

      # Provision the BM25 index and pin the ParadeDB backend for this test.
      FTSBackend.ParadeDB.setup_bm25_index(Repo, embedding_dimension())
      :persistent_term.put({FTSBackend, :backend}, FTSBackend.ParadeDB)
      on_exit(fn -> :persistent_term.put({FTSBackend, :backend}, FTSBackend.Native) end)

      doc = ingest_repro_doc()

      {:ok, grouped} = DocumentProcessor.bm25_search_group_by("PVCs", 20, [])

      section_paths = paths_for_doc(grouped, doc.id)

      assert Enum.any?(section_paths, &("PVCs" in &1)),
             "ParadeDB BM25 did not retrieve the 'PVCs' heading; got: #{inspect(section_paths)}"
    end
  end
end
