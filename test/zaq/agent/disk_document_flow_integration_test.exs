defmodule Zaq.Agent.DiskDocumentFlowIntegrationTest do
  @moduledoc """
  Four incoming messages use the real disk datasource through Executor/Factory/Jido.
  Files live in a unique directory of the existing default volume. The test is
  synchronous because ServerManager's startup database reads use one shared PID,
  which cannot belong to multiple independent SQL Sandbox owners concurrently.
  """
  use Zaq.DataCase, async: false

  alias Zaq.Accounts.People
  alias Zaq.Agent.Executor
  alias Zaq.Agent.ServerManager
  alias Zaq.Agent.Tools.DataSource.GetDocument
  alias Zaq.Agent.Tools.Workflow.RunAgent
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Storage
  alias Zaq.Storage.EntryCatalog
  alias Zaq.Storage.VolumeConfig
  alias Zaq.TestSupport.{DiskConfigFixture, IntegrationAgent, ToolCallingLLMStub}

  @source_content "# Disk flow source\nExact UTF-8 content: café — 42.\n"
  @created_content "# Created by the agent\nPersist these exact bytes.\n"
  @tools ~w(search_documents download_document create_document list_documents)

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
    {:ok, workspace} = EntryCatalog.ensure(volume, directory, "directory")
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
      workspace_id: workspace.id,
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
    assert String.starts_with?(found["materialization_handle"], "mat_")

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
        parent_id: context.workspace_id
      })

    assert listing["count"] == 2

    assert Map.new(listing["records"], &{&1["name"], &1["id"]}) ==
             %{"source.md" => found["id"], "created.md" => created["record"]["id"]}

    listed_source = Enum.find(listing["records"], &(&1["id"] == found["id"]))
    handle = listed_source["materialization_handle"]
    assert String.starts_with?(handle, "mat_")

    downloaded =
      ask(context, "Download disk document #{handle}", "download_document", %{
        materialization_handle: handle
      })

    assert downloaded["record"]["content"] == @source_content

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
        arguments: fn _ ->
          Map.put(Map.delete(common, :path), :parent_id, context.workspace_id)
        end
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
