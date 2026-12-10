defmodule Zaq.Agent.Tools.Ingestion.IndexDocumentTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  import Zaq.Ingestion.ChunkFixtures, only: [list_chunks_by_document: 1]

  alias Zaq.AccountsFixtures

  alias Zaq.Agent.Tools.Ingestion.{
    ChunkContent,
    ConvertDocumentToMarkdown,
    GenerateEmbeddings,
    IndexDocument,
    StoreEmbeddedChunks
  }

  alias Zaq.Agent.Tools.Workflow.LuaEval
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Embedding.Client
  alias Zaq.Engine.Workflows
  alias Zaq.Ingestion.{Chunk, ChunkRefresh, Document}
  alias Zaq.SystemConfigFixtures
  alias Zaq.TestSupport.OpenAIStub

  @dimension 1536

  setup do
    SystemConfigFixtures.seed_embedding_config(%{model: "index-model", dimension: @dimension})
    :ok = Chunk.create_table(@dimension)
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    %{actor: %{user_id: user.id}}
  end

  property "indexes ordered batches of repeated texts with metadata-only child traces", %{
    actor: actor
  } do
    check all(repetitions <- integer(9..11), max_runs: 3) do
      assert_batch_indexing(actor, repetitions)
    end
  end

  defp assert_batch_indexing(actor, repetitions) do
    markdown =
      String.duplicate("# North\n\nNorth content.\n\n# South\n\nSouth content.\n\n", repetitions)

    input = input(markdown)
    test = self()

    stub_embeddings(fn text, conn ->
      send(test, {:embedded, text})
      value = if String.starts_with?(text, "North"), do: 0.125, else: 0.25
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension, value))
    end)

    context = %{actor: actor, tool_call_id: "index", on_tool_event: &send(test, {:child, &1})}

    assert {:ok, %{document_id: id, results: results}} = execute(input, context)

    assert Enum.map(results, &{&1.chunk_index, &1.status}) ==
             Enum.map(1..(2 * repetitions), &{&1, "stored"})

    for {chunk, index} <- Enum.with_index(list_chunks_by_document(id), 1) do
      heading = if rem(index, 2) == 1, do: "North", else: "South"
      value = if rem(index, 2) == 1, do: 0.125, else: 0.25
      assert chunk.chunk_index == index
      assert chunk.section_path == [heading]
      assert chunk.content =~ "#{heading} content."
      assert chunk.embedding == Pgvector.HalfVector.new(List.duplicate(value, @dimension))
      assert is_binary(chunk.metadata["start"])
      assert_received {:embedded, text} when is_binary(text)
    end

    refute_received {:embedded, _text}

    for name <-
          ~w(convert_document_to_markdown chunk_content generate_embeddings store_embedded_chunks generate_embeddings store_embedded_chunks) do
      assert_received {:child,
                       %{kind: :tool_started, tool_name: ^name, data: %{parent_id: "index"}} =
                         started}

      assert_received {:child,
                       %{
                         kind: :tool_completed,
                         tool_name: ^name,
                         data: %{parent_id: "index", outcome: "succeeded"}
                       } = completed}

      assert started.tool_call_id == completed.tool_call_id
      refute Map.has_key?(started.data, :arguments)
      refute Map.has_key?(completed.data, :result)
    end

    refute_received {:child, _event}
  end

  test "resumes committed Markdown after a rate limit and refuses superseded work", %{
    actor: actor
  } do
    input = input("# First\n\nKeep this chunk.\n\n# Second\n\nRetry this chunk.")
    test = self()

    stub_embeddings(fn text, conn ->
      if String.starts_with?(text, "First") do
        Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
      else
        conn
        |> Plug.Conn.put_resp_header("retry-after", "5")
        |> Plug.Conn.put_status(429)
        |> Req.Test.json(%{"error" => "wait"})
      end
    end)

    assert {:ok, %{document_id: id, results: [first, second]}} = execute(input, %{actor: actor})
    assert %{chunk_index: 1, status: "stored"} = first

    assert %{chunk_index: 2, status: "error", error: "rate_limited", retry_after_seconds: 5} =
             second

    assert [committed] = list_chunks_by_document(id)

    stub_embeddings(fn text, conn ->
      send(test, {:embedded, text})
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    resume = %{attempt_id: input.attempt_id}
    assert {:ok, %{document_id: ^id, results: results}} = execute(resume, %{actor: actor})
    assert Enum.map(results, & &1.status) == ["already_stored", "stored"]
    assert_received {:embedded, "Second" <> _}
    refute_received {:embedded, _}
    assert [%{id: retained_id}, _] = list_chunks_by_document(id)
    assert retained_id == committed.id

    newer_id = Ecto.UUID.generate()
    assert {:ok, ^newer_id} = ChunkRefresh.reserve(newer_id, input.record, %{actor: actor})
    assert {:error, %{details: %{reason: :stale_refresh}}} = execute(resume, %{actor: actor})
    refute_received {:embedded, _}
  end

  test "requires a trusted indexing actor before conversion or embedding" do
    input = input("# Private\n\nSource content.")
    test = self()

    assert {:error, %{details: %{reason: :unauthorized}}} =
             execute(input, %{tool_call_id: "denied", on_tool_event: &send(test, {:child, &1})})

    refute Repo.exists?(Document)
    refute Repo.exists?(ChunkRefresh)
    refute_received {:child, _event}
  end

  test "indexes descriptive metadata but takes ancestry only from the seal", %{actor: actor} do
    input = input("# Parent folder\n\nA searchable source.")

    {:ok, signed} =
      Provenance.seal(%{input.record | parent_ids: ["trusted-parent"]}, %{
        "provider" => "disk",
        "config_id" => "test"
      })

    edited = %{
      signed
      | parent_ids: ["forged-parent"],
        name: "display.md",
        url: "https://example.test"
    }

    stub_embeddings(fn _text, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    assert {:ok, %{document_id: id}} = execute(%{input | record: edited}, %{actor: actor})
    assert %{title: "display.md", metadata: metadata} = Repo.get!(Document, id)
    assert metadata["provider_parent_ids"] == ["trusted-parent"]
    assert metadata["provider_url"] == "https://example.test"
  end

  test "returns storage failures per index and keeps successful writes", %{actor: actor} do
    input = input("# First\n\nKeep this chunk.\n\n# Second\n\nReject this vector.")
    context = %{actor: actor}

    stub_embeddings(fn text, conn ->
      value = if String.starts_with?(text, "First"), do: 0.125, else: 1.0e-12
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension, value))
    end)

    assert {:ok, %{document_id: id, results: results}} = execute(input, context)

    assert [
             %{chunk_index: 1, status: "stored"},
             %{chunk_index: 2, status: "error", error: "zero_norm_embedding"}
           ] = results

    assert [%{chunk_index: 1, id: committed_id}] = list_chunks_by_document(id)

    stub_embeddings(fn "Second" <> _, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    assert {:ok, %{results: [%{status: "already_stored"}, %{status: "stored"}]}} =
             execute(%{attempt_id: input.attempt_id}, context)

    assert [%{id: ^committed_id}, %{chunk_index: 2}] = list_chunks_by_document(id)
  end

  test "traces conversion failure without materialized content", %{actor: actor} do
    test = self()
    context = %{actor: actor, tool_call_id: "index", on_tool_event: &send(test, {:child, &1})}
    input = input("# Unsupported mode\n\nOnly the lifecycle should be traced.")

    assert {:error, %{details: %{reason: :unsupported_image_handling}}} =
             execute(Map.put(input, :image_handling, "describe"), context)

    assert_received {:child, %{kind: :tool_started, tool_name: "convert_document_to_markdown"}}

    assert_received {:child,
                     %{
                       kind: :tool_completed,
                       tool_name: "convert_document_to_markdown",
                       data: %{parent_id: "index", outcome: "failed"} = data
                     }}

    refute Map.has_key?(data, :result)
    refute_received {:child, _event}
    refute Repo.exists?(Document)
  end

  test "a rate limit before storage leaves the old index readable", %{actor: actor} do
    first = input("# Previous\n\nKeep this content readable.")
    context = %{actor: actor}

    stub_embeddings(fn _text, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    assert {:ok, %{document_id: id}} = execute(first, context)
    assert [old_chunk] = list_chunks_by_document(id)

    next =
      input(String.duplicate("# North\n\nNorth content.\n\n# South\n\nSouth content.\n\n", 9))

    test = self()

    stub_embeddings(fn text, conn ->
      send(test, {:embedded, text})

      conn
      |> Plug.Conn.put_resp_header("retry-after", "5")
      |> Plug.Conn.put_status(429)
      |> Req.Test.json(%{"error" => "wait"})
    end)

    assert {:ok, %{document_id: nil, results: [first_failure | deferred]}} =
             execute(next, context)

    assert %{status: "error", error: "rate_limited", retry_after_seconds: 5} = first_failure
    assert Enum.map(deferred, & &1.chunk_index) == Enum.to_list(2..18)

    assert Enum.all?(deferred, fn result ->
             match?(
               %{status: "not_attempted", error: "rate_limited", retry_after_seconds: 5},
               result
             )
           end)

    assert_received {:embedded, _text}
    refute_received {:embedded, _text}
    assert [^old_chunk] = list_chunks_by_document(id)

    assert {:error, %{details: %{reason: :materialized_record_required}}} =
             execute(%{attempt_id: next.attempt_id}, context)
  end

  test "executes serialized Record inputs in a workflow and persists child lifecycle only", %{
    actor: actor
  } do
    input = input("# Workflow\n\nIndexed by a workflow.")
    old_router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, old_router) end)

    stub_embeddings(fn _text, conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension))
    end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Index a materialized document",
        status: "active",
        nodes: [%{name: "index", module: inspect(IndexDocument), type: "action", index: 0}],
        edges: []
      })

    serialized = input |> Jason.encode!() |> Jason.decode!()

    assert {:ok, %{id: run_id, status: "completed"}} =
             Workflows.create_and_start_run(workflow, %{
               "actor" => actor,
               "assigns" => %{"input" => serialized}
             })

    assert %{status: "completed", results: %{"document_id" => id}, trace_events: events} =
             Workflows.get_step_run_by_name(run_id, "index")

    assert [%{content: content}] = list_chunks_by_document(id)
    assert content =~ "Indexed by a workflow."
    assert length(events) == 8
    trace = Jason.encode!(events)
    assert trace =~ "convert_document_to_markdown"
    assert trace =~ "store_embedded_chunks"
    refute trace =~ "Indexed by a workflow."
    refute trace =~ input.record.provenance_ref
  end

  test "individual workflow Actions and the coordinator index equivalent chunks", %{actor: actor} do
    old_router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, old_router) end)

    stub_embeddings(fn text, conn ->
      value = if String.starts_with?(text, "First"), do: 0.125, else: 0.25
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension, value))
    end)

    input = input("# First\n\nFirst source text.\n\n# Second\n\nSecond source text.")
    {:ok, workflow} = Workflows.create_workflow(explicit_index_workflow(input.attempt_id))
    record = input.record |> Jason.encode!() |> Jason.decode!()
    assigns = %{"input" => %{"record" => record}}

    assert {:ok, %{id: denied_id, status: "failed"}} =
             Workflows.create_and_start_run(workflow, %{"assigns" => assigns})

    assert %{status: "failed", errors: %{"reason" => ":unauthorized"}} =
             Workflows.get_step_run_by_name(denied_id, "store")

    refute Repo.exists?(Document)

    assert {:ok, %{id: run_id, status: "completed"}} =
             Workflows.create_and_start_run(workflow, %{
               "actor" => actor,
               "assigns" => assigns
             })

    assert %{results: %{"document_id" => id, "results" => results}} =
             Workflows.get_step_run_by_name(run_id, "store")

    assert Enum.map(results, &{&1["chunk_index"], &1["status"]}) == [{1, "stored"}, {2, "stored"}]
    original = Enum.map(list_chunks_by_document(id), &comparable_chunk/1)
    assert length(original) == 2

    assert {:ok, %{document_id: ^id, results: coordinator_results}} =
             execute(%{input | attempt_id: Ecto.UUID.generate()}, %{actor: actor})

    assert Enum.map(coordinator_results, &{&1.chunk_index, &1.status}) ==
             [{1, "stored"}, {2, "stored"}]

    assert Enum.map(list_chunks_by_document(id), &comparable_chunk/1) == original
  end

  defp explicit_index_workflow(attempt_id) do
    select_texts = """
    local texts = {}
    for i, chunk in ipairs(data) do texts[i] = chunk.embedding_input end
    return texts
    """

    pair_chunks = """
    local items = {}
    for _, embedding in ipairs(data.embed.results) do
      if embedding.status == "ok" then
        local chunk = data.chunk.chunks[embedding.index]
        embedding.chunk_index = chunk.chunk_index
        items[#items + 1] = {chunk = chunk, embedding = embedding}
      end
    end
    return items
    """

    nodes = [
      {"convert", ConvertDocumentToMarkdown, %{}},
      {"chunk", ChunkContent, %{"format" => "markdown"}},
      {"select_texts", LuaEval, %{"code" => select_texts}},
      {"embed", GenerateEmbeddings, %{}},
      {"pair_chunks", LuaEval, %{"code" => pair_chunks}},
      {"store", StoreEmbeddedChunks, %{"attempt_id" => attempt_id}}
    ]

    edges = [
      {"convert", "chunk", %{"content" => "content"}},
      {"chunk", "select_texts", %{"data" => "chunks"}},
      {"select_texts", "embed", %{"texts" => "result"}},
      {"embed", "pair_chunks", %{"data" => "__cascade__"}},
      {"pair_chunks", "store",
       %{"items" => "result", "record" => "start.record", "markdown" => "convert.content"}}
    ]

    %{
      name: "Compose document indexing Actions",
      status: "active",
      nodes:
        nodes
        |> Enum.with_index()
        |> Enum.map(fn {{name, module, params}, index} ->
          %{name: name, module: inspect(module), params: params, type: "action", index: index}
        end),
      edges:
        Enum.map(edges, fn {from, to, mapping} ->
          %{"from" => from, "to" => to, "mapping" => mapping}
        end)
    }
  end

  defp comparable_chunk(chunk) do
    chunk
    |> Map.take([:chunk_index, :content, :section_path, :metadata, :language, :embedding])
    |> Map.update!(:metadata, &Map.delete(&1, "section_id"))
  end

  defp input(markdown) do
    record = %Record{
      id: "index-source",
      kind: :file,
      name: "source.md",
      mime_type: "text/markdown",
      content: markdown,
      attributes: %{"provider" => "disk", "config_id" => "test", "encoding" => "utf-8"}
    }

    {:ok, record} =
      Provenance.seal(record, %{
        "provider" => "disk",
        "config_id" => "test",
        "source_metadata" => %{"name" => record.name}
      })

    %{record: record, attempt_id: Ecto.UUID.generate()}
  end

  defp stub_embeddings(reply) do
    Req.Test.stub(Client, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      reply.(Jason.decode!(body)["input"], conn)
    end)
  end

  defp execute(input, context),
    do: Jido.Exec.run(IndexDocument, input, context, timeout: 0, max_retries: 0)
end
