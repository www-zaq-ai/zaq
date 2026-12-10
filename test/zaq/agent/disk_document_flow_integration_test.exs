defmodule Zaq.Agent.DiskDocumentFlowIntegrationTest do
  @moduledoc """
  Four incoming messages use the real disk datasource through Executor/Factory/Jido.
  Files live in a unique directory of the existing default volume. The test is
  synchronous because ServerManager's startup database reads use one shared PID,
  which cannot belong to multiple independent SQL Sandbox owners concurrently.
  """
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Agent.Executor
  alias Zaq.Agent.ServerManager
  alias Zaq.Agent.Tools.ActionContract
  alias Zaq.Agent.Tools.DataSource.{CreateDocument, DownloadDocument, GetDocument}
  alias Zaq.Agent.Tools.Ingestion.{ConvertDocumentToMarkdown, IndexDocument}
  alias Zaq.Agent.Tools.Workflow.RunAgent
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Event
  alias Zaq.Ingestion
  alias Zaq.Ingestion.{Chunk, Document, DocumentProcessor, FTSBackend}
  alias Zaq.Storage
  alias Zaq.Storage.EntryCatalog
  alias Zaq.Storage.Materializers.DiskDocument
  alias Zaq.Storage.VolumeConfig
  alias Zaq.SystemConfigFixtures

  alias Zaq.TestSupport.{
    DiskConfigFixture,
    IntegrationAgent,
    MultiAgentOpenAIStub,
    OpenAIStub,
    ToolCallingLLMStub
  }

  @source_content "# Disk flow source\nExact UTF-8 content: café — 42.\n"
  @created_content "# Created by the agent\nPersist these exact bytes.\n"
  @tools ~w(search_documents download_document create_document list_documents)
  @pdf Path.expand("../../fixtures/offline_conversion/pdf_with_image.pdf", __DIR__)
  @vision_description "A blue rectangle sits beside an amber disk on a pale background."
  @dimension 1536

  setup do
    disk_config = DiskConfigFixture.get_or_create!()

    {:ok, storage_opts} = VolumeConfig.opts_for_channel_config(disk_config)
    storage_config = Keyword.fetch!(storage_opts, :storage_config)
    volume = Keyword.fetch!(storage_config, :default_volume)
    namespace = "agent-disk-flow-#{Ecto.UUID.generate()}"
    directory = "#{namespace}/workspace"
    path = "#{volume}/#{directory}"
    {:ok, owned_root} = Storage.resolve_path(volume, namespace, storage_opts)
    {:ok, absolute_dir} = Storage.resolve_path(volume, directory, storage_opts)
    File.mkdir_p!(absolute_dir)
    on_exit(fn -> File.rm_rf!(owned_root) end)
    File.write!(Path.join(absolute_dir, "source.md"), @source_content)
    neighbor = Path.join(owned_root, "neighbor")
    File.mkdir!(neighbor)
    File.write!(Path.join(neighbor, "source.md"), "Unrelated document; leave unchanged.")

    {:ok, person} = People.create_person(%{full_name: "Reader #{directory}"})
    {:ok, folder} = EntryCatalog.ensure(volume, namespace, "directory")
    {:ok, source} = EntryCatalog.ensure(volume, "#{directory}/source.md", "file")
    {:ok, _neighbor} = EntryCatalog.ensure(volume, "#{namespace}/neighbor/source.md", "file")

    {:ok, _grant} =
      Storage.grant_document_access(
        folder.id,
        %{person_id: person.id, access_rights: ["read", "write"]}
      )

    scope = %{
      directory: directory,
      path: path,
      absolute_dir: absolute_dir,
      neighbor: neighbor,
      config_id: to_string(disk_config.id),
      person: person,
      source: source
    }

    {:ok, scope}
  end

  test "search, download, create and list preserve disk identity and content", context do
    context = Map.put(context, :agent, configured_agent(context))

    search =
      ask(context, "Search disk documents for source.md", "search_documents", %{
        provider: "disk",
        config_id: context.config_id,
        path: context.path,
        query: "source.md"
      })

    assert search["count"] == 1
    assert [found] = search["records"]
    assert found["id"] == context.source.id
    assert found["name"] == "source.md"
    assert found["content"] == nil
    handle = found["materialization_handle"]
    assert is_binary(handle)
    assert String.starts_with?(handle, "mat_")

    downloaded =
      ask(context, "Download disk document #{handle}", "download_document", %{
        materialization_handle: handle
      })

    assert downloaded["record"]["content"] == @source_content

    created =
      ask(
        context,
        "Create disk document created.md with content:\n#{@created_content}",
        "create_document",
        %{
          provider: "disk",
          config_id: context.config_id,
          path: context.path,
          name: "created.md",
          content: @created_content
        }
      )

    assert created["record"]["name"] == "created.md"
    assert created["record"]["id"] != found["id"]
    assert File.read!(Path.join(context.absolute_dir, "created.md")) == @created_content
    assert File.read!(Path.join(context.absolute_dir, "source.md")) == @source_content

    listing =
      ask(context, "List disk documents", "list_documents", %{
        provider: "disk",
        config_id: context.config_id,
        path: context.path
      })

    assert listing["count"] == 2

    assert Map.new(listing["records"], &{&1["name"], &1["id"]}) ==
             %{"source.md" => found["id"], "created.md" => created["record"]["id"]}

    assert Enum.sort(File.ls!(context.absolute_dir)) == ["created.md", "source.md"]
    assert File.ls!(context.neighbor) == ["source.md"]

    assert File.read!(Path.join(context.neighbor, "source.md")) ==
             "Unrelated document; leave unchanged."

    refute_received {:llm_stub_error, _}
    refute_received {:llm_tool_call, _, _}
    refute_received {:llm_tool_result, _, _}
    refute_received {:openai_request, _, _, _, _}
  end

  for record_source <- ["record", "get_document.record"] do
    @tag record_source: record_source
    test "GetDocument supplies a lazy Record via #{record_source} that the workflow agent downloads",
         context do
      assert_lazy_workflow_download(context)
    end
  end

  test "an Agent receives only its selected document processing tool", context do
    {child, endpoint} =
      ToolCallingLLMStub.server(
        [
          %{
            match: &String.starts_with?(&1, "Chunk a line"),
            tool: "chunk_content",
            arguments: fn _message -> %{content: "A searchable line.", format: "text"} end
          }
        ],
        final_response: "Chunked the line."
      )

    start_supervised!(child)

    agent =
      IntegrationAgent.create!(
        endpoint,
        context.directory,
        "Use the selected tool to chunk the requested content.",
        ["ingestion.chunk_content"]
      )

    incoming = %Incoming{
      content: "Chunk a line",
      channel_id: context.directory,
      provider: :web,
      person: context.person
    }

    assert %{body: "Chunked the line.", metadata: %{error: false}} =
             Executor.run(incoming, agent_id: to_string(agent.id), scope: context.directory)

    assert_received {:llm_tool_result, "chunk_content",
                     %{
                       "ok" => true,
                       "result" => %{"chunks" => [%{"content" => "A searchable line."}]}
                     }}

    for _ <- 1..2 do
      assert_received {:openai_request, "POST", "/v1/responses", _, body}

      assert %{"tools" => [%{"name" => "chunk_content", "parameters" => schema}]} =
               Jason.decode!(body)

      assert schema["properties"]["content"]["type"] == "string"
    end
  end

  test "a workflow converts a metadata-bearing Disk download and saves Markdown without indexing",
       context do
    use_disk_workflow_router()
    actor = %{person: %{id: context.person.id}, provider: :web}

    destination = Path.join(context.absolute_dir, "exports")
    File.mkdir!(destination)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Save a disk download as Markdown",
        status: "active",
        nodes:
          disk_download_nodes(context) ++
            [
              %{
                name: "convert",
                type: "action",
                module: inspect(ConvertDocumentToMarkdown),
                index: 2
              },
              %{
                name: "save",
                type: "action",
                module: inspect(CreateDocument),
                index: 3,
                params: %{
                  "provider" => "disk",
                  "config_id" => context.config_id,
                  "path" => "#{context.path}/exports"
                }
              }
            ],
        edges: [
          %{"from" => "get", "to" => "download", "mapping" => %{"record" => "record"}},
          %{"from" => "download", "to" => "convert", "mapping" => %{"record" => "record"}},
          %{
            "from" => "convert",
            "to" => "save",
            "mapping" => %{"content" => "content", "mime_type" => "mime_type", "name" => "name"}
          }
        ]
      })

    assert {:ok, %{id: run_id, status: "completed"}} =
             Workflows.create_and_start_run(workflow, %{
               "actor" => actor,
               "assigns" => %{}
             })

    assert %{results: %{"record" => source}} = Workflows.get_step_run_by_name(run_id, "get")

    assert %{results: %{"record" => downloaded}} =
             Workflows.get_step_run_by_name(run_id, "download")

    assert downloaded["provenance_ref"] == source["provenance_ref"]
    assert downloaded["parent_ids"] == source["parent_ids"]
    assert downloaded["name"] == "source.md"
    assert downloaded["content"] == @source_content

    assert %{results: %{"record" => %{"name" => "source.md"}}} =
             Workflows.get_step_run_by_name(run_id, "save")

    assert File.read!(Path.join(destination, "source.md")) == @source_content
    refute Repo.exists?(Document)
  end

  test "a workflow indexes the Record returned by its Disk download", context do
    use_disk_workflow_router()
    :ok = Chunk.create_table(@dimension)
    SystemConfigFixtures.seed_embedding_config(%{dimension: @dimension})

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(@dimension, 0.125))
    end)

    admin = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    attempt_id = Ecto.UUID.generate()

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Index a Disk download",
        status: "active",
        nodes:
          disk_download_nodes(context) ++
            [
              %{
                name: "index",
                type: "action",
                module: inspect(IndexDocument),
                index: 2,
                params: %{"attempt_id" => attempt_id}
              }
            ],
        edges: [
          %{"from" => "get", "to" => "download", "mapping" => %{"record" => "record"}},
          %{"from" => "download", "to" => "index", "mapping" => %{"record" => "record"}}
        ]
      })

    actor = %{user_id: admin.id, person_id: context.person.id}

    assert {:ok, %{id: run_id, status: "completed"}} =
             Workflows.create_and_start_run(workflow, %{"actor" => actor, "assigns" => %{}})

    assert %{results: %{"document_id" => id, "attempt_id" => ^attempt_id}} =
             Workflows.get_step_run_by_name(run_id, "index")

    assert %{results: %{"record" => downloaded}} =
             Workflows.get_step_run_by_name(run_id, "download")

    assert %Document{content: @source_content, metadata: metadata} = Repo.get!(Document, id)
    assert metadata["provider_parent_ids"] == downloaded["parent_ids"]
    assert downloaded["parent_ids"] != []
    assert Ingestion.list_document_permissions(id) == []
  end

  defp use_disk_workflow_router do
    router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, router) end)
  end

  defp disk_download_nodes(context) do
    [
      %{
        name: "get",
        type: "action",
        module: inspect(GetDocument),
        index: 0,
        params: %{
          "provider" => "disk",
          "document_id" => context.source.id,
          "config_id" => context.config_id
        }
      },
      %{name: "download", type: "action", module: inspect(DownloadDocument), index: 1}
    ]
  end

  test "record-based download rejects a handle for a different source", context do
    actor = %{person_id: context.person.id}

    assert {:ok, %{record: source}} =
             ActionContract.execute(
               GetDocument,
               %{provider: "disk", document_id: context.source.id, config_id: context.config_id},
               %{actor: actor, node_router: Zaq.NodeRouter}
             )

    {:ok, other_handle} = DiskDocument.issue("other-file", %{"config_id" => context.config_id})

    assert {:error, %{details: %{reason: :download_source_mismatch}}} =
             ActionContract.execute(
               DownloadDocument,
               %{record: %{source | materialization_handle: other_handle}},
               %{actor: actor, node_router: Zaq.NodeRouter}
             )
  end

  for mode <- [:individual, :coordinator] do
    @tag pdf_mode: mode
    test "a real Agent indexes a PDF with an embedded image using #{mode} Actions", context do
      assert_pdf_indexing(context, context.pdf_mode)
    end
  end

  defp assert_pdf_indexing(context, mode) do
    import Zaq.Ingestion.ChunkFixtures, only: [list_chunks_by_document: 1]

    FTSBackend.reset_cache()
    :persistent_term.put({FTSBackend, :backend}, FTSBackend.Native)
    on_exit(&FTSBackend.reset_cache/0)
    :ok = Chunk.create_table(@dimension)
    File.cp!(@pdf, Path.join(context.absolute_dir, "atlas.pdf"))

    {:ok, source} =
      EntryCatalog.ensure(context.source.volume, "#{context.directory}/atlas.pdf", "file")

    admin = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    actor = %{user_id: admin.id, person_id: context.person.id}
    attempt_id = Ecto.UUID.generate()
    :ok = configure_pdf_providers()
    {agent, steps} = pdf_agent(context, source, attempt_id, mode)

    incoming = %Incoming{
      content: "Index the atlas PDF.",
      channel_id: context.directory,
      provider: :web,
      person: context.person
    }

    event = Event.new(incoming, :agent, actor: actor)

    assert %{body: "Indexed the atlas.", metadata: %{error: false} = metadata} =
             Executor.run(incoming,
               agent_id: to_string(agent.id),
               scope: context.directory,
               event: event,
               node_router: Zaq.NodeRouter
             )

    if mode == :coordinator, do: assert_pdf_child_traces(metadata.tool_calls)

    for {name, position} <- Enum.with_index(steps, 1) do
      assert_received {:pdf_tool_result, ^position, ^name, %{"ok" => true}}
    end

    assert_received {:pdf_index_result,
                     %{"document_id" => id, "attempt_id" => ^attempt_id, "results" => outcomes}}

    assert is_integer(id), "indexing did not return a document: #{inspect(outcomes)}"
    assert Enum.all?(outcomes, &(&1["status"] == "stored"))
    document = Repo.get!(Document, id)
    key = "data_source/disk/#{context.config_id}/#{source.id}"
    assert document.source == key
    assert document.title == "atlas.pdf"
    assert document.content =~ "amber lantern"
    assert document.content =~ @vision_description

    chunks = list_chunks_by_document(id)
    assert chunks != []

    for {chunk, index} <- Enum.with_index(chunks, 1) do
      assert chunk.chunk_index == index
      assert chunk.embedding == Pgvector.HalfVector.new(List.duplicate(0.125, @dimension))
      assert is_binary(chunk.metadata["start"])
      assert_received {:pdf_embedding, embedded}

      assert embedded ==
               Zaq.Ingestion.DocumentChunker.Chunk.embedding_input(
                 chunk.content,
                 chunk.section_path
               )
    end

    refute_received {:pdf_embedding, _}
    assert_received :pdf_vision_image
    refute_received :pdf_vision_image

    {:ok, _grant} = Ingestion.set_document_permission(id, :person, context.person.id, ["read"])

    for phrase <- ["amber lantern", "amber disk"] do
      assert {:ok, matches} =
               DocumentProcessor.query_extraction(phrase,
                 search_mode: :keyword,
                 language: hd(chunks).language,
                 person_id: context.person.id,
                 source_filter: ["data_source/disk/#{context.config_id}"]
               )

      assert Enum.any?(matches, &String.contains?(&1["content"], phrase)),
             "expected authorized keyword retrieval for #{phrase}"
    end
  end

  defp assert_pdf_child_traces(calls) do
    root = Enum.find(calls, &(&1["name"] == "index_document"))
    children = Enum.filter(calls, &(&1["parent_id"] == root["id"]))

    assert Enum.map(children, & &1["name"]) ==
             ~w(convert_document_to_markdown chunk_content generate_embeddings store_embedded_chunks)

    assert Enum.all?(children, fn child ->
             child["outcome"] == "succeeded" and
               not Map.has_key?(child, "arguments") and child["response"] in [nil, "nil"]
           end)
  end

  defp configure_pdf_providers do
    test = self()

    {_server, endpoint} =
      OpenAIStub.start!(
        fn
          %{request_path: "/v1/embeddings"}, body ->
            send(test, {:pdf_embedding, Jason.decode!(body)["input"]})
            {200, OpenAIStub.embedding_response(@dimension, 0.125)}

          %{request_path: "/v1/chat/completions"}, body ->
            assert vision_request_has_image?(Jason.decode!(body))
            send(test, :pdf_vision_image)
            {200, OpenAIStub.chat_completion(@vision_description)}
        end,
        test
      )

    SystemConfigFixtures.seed_image_to_text_config(%{endpoint: endpoint, api_key: "test-key"})
    SystemConfigFixtures.seed_embedding_config(%{endpoint: endpoint, dimension: @dimension})
    client_config = Application.fetch_env!(:zaq, Zaq.Embedding.Client)
    Application.put_env(:zaq, Zaq.Embedding.Client, Keyword.delete(client_config, :req_options))
    on_exit(fn -> Application.put_env(:zaq, Zaq.Embedding.Client, client_config) end)

    :ok
  end

  defp vision_request_has_image?(%{"messages" => messages}) do
    for %{"content" => parts} <- messages,
        is_list(parts),
        %{"image_url" => %{"url" => "data:image/" <> image}} <- parts,
        [_, base64] <- [String.split(image, ";base64,", parts: 2)],
        reduce: false do
      found -> found or byte_size(Base.decode64!(base64)) > 100
    end
  end

  defp pdf_agent(context, source, attempt_id, mode) do
    steps = ["get_document", "download_document"] ++ pdf_steps(mode)
    test = self()
    state = start_supervised!({Agent, fn -> {0, %{}} end})

    {_server, endpoint} =
      OpenAIStub.start!(
        fn %{request_path: "/v1/responses"}, body ->
          request = MultiAgentOpenAIStub.decode_request!(body)
          assert Enum.sort(Enum.map(request["tools"], & &1["name"])) == Enum.sort(steps)

          {position, outputs} = Agent.get(state, & &1)
          outputs = pdf_tool_output(body, position, steps, outputs, test)
          Agent.update(state, fn _ -> {position + 1, outputs} end)
          model = request["model"]

          case Enum.at(steps, position) do
            nil ->
              send(test, {:pdf_index_result, Map.fetch!(outputs, List.last(steps))})
              {200, MultiAgentOpenAIStub.text_sse("Indexed the atlas.", model)}

            name ->
              args = pdf_tool_input(name, outputs, source.id, context.config_id, attempt_id)

              {200,
               MultiAgentOpenAIStub.tool_call_sse(name, args,
                 model: model,
                 call_id: "call_#{position + 1}",
                 fc_id: "fc_#{position + 1}"
               )}
          end
        end,
        test
      )

    keys =
      Enum.map(steps, fn
        name when name in ["get_document", "download_document"] -> "data_source." <> name
        name -> "ingestion." <> name
      end)

    {IntegrationAgent.create!(endpoint, context.directory, "Index the selected document.", keys),
     steps}
  end

  defp pdf_steps(:individual),
    do: ~w(convert_document_to_markdown chunk_content generate_embeddings store_embedded_chunks)

  defp pdf_steps(:coordinator), do: ["index_document"]

  defp pdf_tool_output(_body, 0, _steps, outputs, _test), do: outputs

  defp pdf_tool_output(body, position, steps, outputs, test) do
    id = "call_#{position}"
    name = Enum.at(steps, position - 1)

    assert %{output: %{"ok" => true, "result" => result} = output} =
             Enum.find(MultiAgentOpenAIStub.tool_results(body), &(&1.call_id == id))

    send(test, {:pdf_tool_result, position, name, output})
    Map.put(outputs, name, result)
  end

  defp pdf_tool_input("get_document", _outputs, id, config_id, _attempt),
    do: %{provider: "disk", document_id: id, config_id: config_id}

  defp pdf_tool_input("download_document", outputs, _id, _config, _attempt) do
    assert %{"materialization_handle" => "mat_" <> _, "provenance_ref" => "prov_" <> _} =
             record = outputs["get_document"]["record"]

    %{record: record}
  end

  defp pdf_tool_input("convert_document_to_markdown", outputs, _id, _config, _attempt),
    do: %{record: outputs["download_document"]["record"], image_handling: "describe"}

  defp pdf_tool_input("chunk_content", outputs, _id, _config, _attempt),
    do: %{content: outputs["convert_document_to_markdown"]["content"]}

  defp pdf_tool_input("generate_embeddings", outputs, _id, _config, _attempt),
    do: %{texts: Enum.map(outputs["chunk_content"]["chunks"], & &1["embedding_input"])}

  defp pdf_tool_input("store_embedded_chunks", outputs, _id, _config, attempt) do
    items =
      for {chunk, vector} <-
            Enum.zip(
              outputs["chunk_content"]["chunks"],
              outputs["generate_embeddings"]["results"]
            ) do
        assert vector["index"] == chunk["chunk_index"]
        assert "vec_" <> _ = vector["vector"]
        %{chunk: chunk, embedding: Map.put(vector, "chunk_index", chunk["chunk_index"])}
      end

    %{
      attempt_id: attempt,
      record: outputs["download_document"]["record"],
      markdown: outputs["convert_document_to_markdown"]["content"],
      items: items
    }
  end

  defp pdf_tool_input("index_document", outputs, _id, _config, attempt),
    do: %{
      record: outputs["download_document"]["record"],
      attempt_id: attempt,
      image_handling: "describe"
    }

  defp assert_lazy_workflow_download(context) do
    router = Application.fetch_env!(:zaq, :node_router)
    Application.put_env(:zaq, :node_router, Zaq.NodeRouter)
    on_exit(fn -> Application.put_env(:zaq, :node_router, router) end)

    answer = "I read the workflow document."

    routes = [
      %{
        match: &String.starts_with?(&1, "Read the workflow document"),
        tool: "download_document",
        arguments: fn message ->
          refute message =~ @source_content

          assert [_, handle] =
                   Regex.run(~r/"materialization_handle":"(mat_[A-Za-z0-9_-]+)"/, message)

          %{materialization_handle: handle}
        end
      }
    ]

    {child, endpoint} =
      ToolCallingLLMStub.server(routes,
        final_response: answer
      )

    start_supervised!(child)

    agent =
      IntegrationAgent.create!(
        endpoint,
        "workflow-#{context.directory}",
        "Download the attached document and read it.",
        ["data_source.download_document"]
      )

    on_exit(fn -> ServerManager.stop_server(agent) end)

    {:ok, workflow} =
      Workflows.create_workflow(%{
        name: "Read a Disk document",
        status: "active",
        nodes: [
          %{
            name: "get_document",
            type: "action",
            module: inspect(GetDocument),
            index: 0,
            params: %{
              "provider" => "disk",
              "document_id" => context.source.id,
              "config_id" => context.config_id
            }
          },
          %{
            name: "read",
            type: "action",
            module: inspect(RunAgent),
            index: 1,
            params: %{"agent_id" => agent.id, "input" => "Read the workflow document"}
          }
        ],
        edges: [
          %{
            "from" => "get_document",
            "to" => "read",
            "mapping" => %{"attachments" => context.record_source}
          }
        ]
      })

    actor = %{person: %{id: context.person.id}, provider: :web}

    assert {:ok, run} =
             Workflows.create_and_start_run(workflow, %{"actor" => actor, "assigns" => %{}})

    assert_received {:llm_tool_call, "download_document",
                     %{"materialization_handle" => "mat_" <> _}}

    assert_received {:llm_tool_result, "download_document",
                     %{"ok" => true, "result" => %{"record" => %{"content" => @source_content}}}}

    refute_received {:llm_stub_error, _}

    assert %{status: "completed", results: %{"record" => record}} =
             Workflows.get_step_run_by_name(run.id, "get_document")

    assert record["id"] == context.source.id
    assert record["content"] == nil
    assert is_binary(record["materialization_handle"])

    assert_received {:openai_request, "POST", "/v1/responses", _, initial_request}
    refute String.contains?(initial_request, record["materialization_handle"])
    refute String.contains?(initial_request, record["provenance_ref"])

    assert %{status: "completed", results: %{"output" => ^answer}} =
             Workflows.get_step_run_by_name(run.id, "read")

    assert run.status == "completed"
  end

  defp ask(context, message, tool, arguments) do
    incoming = %Incoming{
      content: message,
      channel_id: context.directory,
      provider: :web,
      person: context.person
    }

    outgoing =
      Executor.run(incoming, agent_id: to_string(context.agent.id), scope: context.directory)

    assert_received {:llm_tool_call, ^tool, observed_arguments}
    assert observed_arguments == arguments |> Jason.encode!() |> Jason.decode!()
    assert_received {:llm_tool_result, ^tool, result}
    assert result["ok"] == true, inspect(result)
    assert outgoing.metadata.error == false
    assert outgoing.body == "Observed #{tool}: #{Jason.encode!(result)}"

    for _ <- 1..2 do
      assert_received {:openai_request, "POST", "/v1/responses", _, body}
      names = body |> Jason.decode!() |> Map.fetch!("tools") |> Enum.map(& &1["name"])
      assert Enum.sort(names) == Enum.sort(@tools)
    end

    result["result"]
  end

  defp configured_agent(context) do
    common = %{provider: "disk", config_id: context.config_id, path: context.path}

    routes = [
      %{
        match: &String.contains?(&1, "Search disk documents for "),
        tool: "search_documents",
        arguments: fn message ->
          Map.put(common, :query, after_marker(message, "Search disk documents for "))
        end
      },
      %{
        match: &String.contains?(&1, "Download disk document "),
        tool: "download_document",
        arguments: fn message ->
          %{materialization_handle: after_marker(message, "Download disk document ")}
        end
      },
      %{
        match: &String.contains?(&1, "Create disk document "),
        tool: "create_document",
        arguments: fn message ->
          [name, content] =
            message
            |> after_marker("Create disk document ")
            |> String.split(" with content:\n", parts: 2)

          Map.merge(common, %{name: name, content: content})
        end
      },
      %{
        match: &String.contains?(&1, "List disk documents"),
        tool: "list_documents",
        arguments: fn _ -> common end
      }
    ]

    {child, endpoint} =
      ToolCallingLLMStub.server(routes,
        max_interactions: 4,
        final_response: fn %{tool: tool, tool_result: result} ->
          "Observed #{tool}: #{Jason.encode!(result)}"
        end
      )

    start_supervised!(child)

    IntegrationAgent.create!(
      endpoint,
      context.directory,
      "Use the enabled disk tools to fulfill each request.",
      Enum.map(@tools, &("data_source." <> &1))
    )
  end

  defp after_marker(message, marker) do
    message
    |> String.replace(~r/\n\n\[Input context: [^\n]*\]\z/, "")
    |> String.split(marker, parts: 2)
    |> List.last()
  end
end
