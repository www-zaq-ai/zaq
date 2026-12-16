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
  alias Zaq.Agent.Tools.DataSource.CreateDocument
  alias Zaq.Agent.Tools.DataSource.GetDocument
  alias Zaq.Agent.Tools.DataSource.ListDocuments
  alias Zaq.Agent.Tools.DataSource.UpdateDocument
  alias Zaq.Agent.Tools.Workflow.RunAgent
  alias Zaq.Contracts.RecordPage
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Messages.Incoming
  alias Zaq.Engine.Workflows
  alias Zaq.Events.TrustedContext
  alias Zaq.Repo
  alias Zaq.Storage
  alias Zaq.Storage.EntryCatalog
  alias Zaq.Storage.VolumeConfig
  alias Zaq.TestSupport.{DiskConfigFixture, IntegrationAgent, ToolCallingLLMStub}
  alias ZaqWeb.Live.BO.DataSourceEvents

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
    {:ok, source} = EntryCatalog.ensure(volume, "#{directory}/source.md", "file")
    {:ok, _neighbor} = EntryCatalog.ensure(volume, "#{namespace}/neighbor/source.md", "file")

    {:ok, _grant} =
      Storage.grant_document_access(
        folder.id,
        %{person_id: person.id, access_rights: ["read", "write"]}
      )

    scope = %{
      folder_id: folder.id,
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

    params = %{provider: "disk", config_id: context.config_id, path: context.path, page_size: 1}
    actor = %{person: %{id: context.person.id}, provider: :web}
    tool_context = %{node_router: Zaq.NodeRouter, actor: actor}

    assert {:ok, %{count: 1, records: [first], pagination: %{has_more?: true, cursor: cursor}}} =
             ListDocuments.run(params, tool_context)

    assert is_binary(cursor) and cursor != ""

    assert {:ok, %{count: 1, records: [second], pagination: %{has_more?: false, cursor: nil}}} =
             ListDocuments.run(Map.put(params, :cursor, cursor), tool_context)

    assert [first.id, second.id] == Enum.map(listing["records"], & &1["id"])

    assert {:ok, %{__struct__: RecordPage, count: 1} = first_page} =
             Jido.Exec.run(ListDocuments, params, tool_context)

    assert Enum.map(first_page.records, & &1.id) == [first.id]
    assert first_page.resource_type == :item
    assert first_page.stats.returned == 1
    assert %{cursor: validated_cursor, has_more?: true} = first_page.pagination
    assert is_binary(validated_cursor) and validated_cursor != ""

    next_params = Map.put(params, :cursor, validated_cursor)

    assert {:ok, %RecordPage{} = last_page} =
             Jido.Exec.run(ListDocuments, next_params, tool_context)

    assert Enum.map(last_page.records, & &1.id) == [second.id]
    assert %{cursor: nil, has_more?: false} = last_page.pagination

    assert {:error, error} =
             Jido.Exec.run(ListDocuments, %{next_params | cursor: "invalid"}, tool_context)

    assert Exception.message(error) =~ "Data source document listing failed"

    assert Enum.sort(File.ls!(context.absolute_dir)) == ["created.md", "source.md"]
    assert File.ls!(context.neighbor) == ["source.md"]

    assert File.read!(Path.join(context.neighbor, "source.md")) ==
             "Unrelated document; leave unchanged."

    refute_received {:llm_stub_error, _}
    refute_received {:llm_tool_call, _, _}
    refute_received {:llm_tool_result, _, _}
    refute_received {:openai_request, _, _, _, _}
  end

  test "ListDocuments uses trusted BO access for disk roots and nested files", context do
    root = %{provider: "disk", config_id: context.config_id, path: "/"}
    nested = %{root | path: context.path}
    reader = %{person_id: context.person.id, role: %{name: "staff"}}
    {:ok, other} = People.create_person(%{full_name: "Other #{context.directory}"})
    restricted = %{person_id: other.id, role: %{name: "staff"}}
    admin = %{restricted | role: %{name: "super_admin"}}

    assert {:ok, %RecordPage{resource_type: :item, records: entries}} =
             ListDocuments.run(root, listing_context(reader))

    assert Enum.any?(entries, &(&1.id == context.folder_id))
    refute Enum.any?(entries, &(&1.id == context.source.id))

    for user <- [reader, admin] do
      assert {:ok,
              %RecordPage{records: [file], stats: %{returned: 1}, pagination: %{has_more?: false}}} =
               ListDocuments.run(nested, listing_context(user))

      assert file.id == context.source.id
    end

    for user <- [restricted, nil] do
      assert {:ok, %RecordPage{records: []}} = ListDocuments.run(nested, listing_context(user))

      forged =
        Map.merge(nested, %{skip_permissions: true, actor: reader, include_permissions: true})

      assert {:ok, %RecordPage{records: []}} = ListDocuments.run(forged, listing_context(user))
    end
  end

  test "validated disk listings isolate volumes and bind the cursor to its directory" do
    config = DiskConfigFixture.get_or_create!()
    namespace = "agent-disk-volumes-#{Ecto.UUID.generate()}"
    root = Path.join(VolumeConfig.base_path(), namespace)
    on_exit(fn -> File.rm_rf!(root) end)

    volumes =
      for name <- ~w(first second empty missing) do
        %{"name" => name, "path" => Path.join(namespace, name)}
      end

    config
    |> ChannelConfig.changeset(%{settings: %{"volumes" => volumes}})
    |> Repo.update!()

    for volume <- ~w(first second) do
      File.mkdir_p!(Path.join([root, volume, "nested"]))
      File.write!(Path.join([root, volume, "root.md"]), volume)
      File.write!(Path.join([root, volume, "nested", "child.md"]), volume)
    end

    File.mkdir_p!(Path.join(root, "empty"))

    params = %{provider: "disk", config_id: to_string(config.id), path: "/"}
    admin = listing_context(%{role: %{name: "super_admin"}})

    assert {:ok, %RecordPage{records: all}} = Jido.Exec.run(ListDocuments, params, admin)

    assert Enum.map(all, & &1.attributes["source"]) ==
             ~w(first/nested first/root.md second/nested second/root.md)

    scoped = Map.put(params, :scope_id, "first")

    assert {:ok, %RecordPage{records: scoped_records}} =
             Jido.Exec.run(ListDocuments, scoped, admin)

    assert Enum.map(scoped_records, & &1.id) == Enum.map(Enum.take(all, 2), & &1.id)

    [first_folder, first_file, second_folder, _second_file] = all

    assert {:error, error} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: first_file, changes: %{destination_record: second_folder}},
               admin
             )

    assert Exception.message(error) =~ "cross_volume_move_unsupported"
    assert File.read!(Path.join([root, "first", "root.md"])) == "first"
    refute File.exists?(Path.join([root, "second", "nested", "root.md"]))

    first_root = Map.merge(params, %{scope_id: "first", filters: %{"parent" => "first"}})

    assert {:ok, %RecordPage{records: [folder], pagination: %{cursor: cursor, has_more?: true}}} =
             Jido.Exec.run(ListDocuments, Map.put(first_root, :page_size, 1), admin)

    assert folder.attributes["source"] == "first/nested"

    assert {:ok, %RecordPage{records: [file], pagination: %{cursor: nil, has_more?: false}}} =
             Jido.Exec.run(
               ListDocuments,
               Map.merge(first_root, %{page_size: 1, cursor: cursor}),
               admin
             )

    assert file.attributes["source"] == "first/root.md"

    nested = Map.merge(params, %{scope_id: "first", path: "first/nested"})

    assert {:ok, %RecordPage{records: [child]}} = Jido.Exec.run(ListDocuments, nested, admin)
    assert child.attributes["source"] == "first/nested/child.md"

    assert {:ok, %RecordPage{records: [relative]}} =
             Jido.Exec.run(ListDocuments, %{nested | path: "nested"}, admin)

    assert relative.id == child.id

    for conflicting <- [
          %{nested | path: "second/nested"},
          Map.put(scoped, :filters, %{"parent" => "second/nested"}),
          Map.put(%{nested | path: "second/nested"}, :filters, %{"parent" => "first"})
        ] do
      assert {:error, error} = Jido.Exec.run(ListDocuments, conflicting, admin, max_retries: 0)
      assert Exception.message(error) =~ "conflicting_source_scope"
    end

    assert {:error, error} =
             Jido.Exec.run(ListDocuments, %{scoped | scope_id: "unknown"}, admin, max_retries: 0)

    assert Exception.message(error) =~ "invalid_source_scope"

    assert {:error, error} = Jido.Exec.run(ListDocuments, Map.put(nested, :cursor, cursor), admin)
    assert Exception.message(error) =~ "cursor_context_mismatch"

    empty = Map.merge(params, %{scope_id: "empty", filters: %{"parent" => "empty"}})

    assert {:ok, %RecordPage{records: [], stats: %{returned: 0}}} =
             Jido.Exec.run(ListDocuments, empty, admin)

    assert {:error, error} =
             Jido.Exec.run(
               ListDocuments,
               %{empty | scope_id: "missing", filters: %{"parent" => "missing"}},
               admin
             )

    assert Exception.message(error) =~ "not_a_directory"

    File.mkdir_p!(Path.join([root, "first", "first", "nested"]))
    same_named_child = %{nested | path: "first/first/nested"}
    assert {:ok, %RecordPage{records: []}} = Jido.Exec.run(ListDocuments, same_named_child, admin)

    assert {:ok, %RecordPage{records: [listed_child]}} =
             Jido.Exec.run(ListDocuments, nested, admin)

    assert listed_child.id == child.id

    assert {:error, error} =
             Jido.Exec.run(
               UpdateDocument,
               %{
                 record: first_file,
                 changes: %{path: nested.path, name: "child.md", content: "replacement"}
               },
               admin
             )

    assert Exception.message(error) =~ "destination_exists"
    assert File.read!(Path.join(root, "first/root.md")) == "first"
    assert File.read!(Path.join(root, "first/nested/child.md")) == "first"
    refute File.exists?(Path.join(root, "first/first/nested/child.md"))

    assert {:ok, %{record: moved}} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: first_file, changes: %{path: nested.path}},
               admin
             )

    assert moved.id == first_file.id
    assert moved.parent_id == first_folder.id
    assert moved.path == "nested/root.md"
    assert File.read!(Path.join(root, "first/nested/root.md")) == "first"
    refute File.exists?(Path.join(root, "first/root.md"))
    refute File.exists?(Path.join(root, "first/first/nested/root.md"))
    assert EntryCatalog.get_active("first", "nested/root.md").id == first_file.id
    refute EntryCatalog.get_active("first", "first/nested/root.md")

    assert {:ok, %RecordPage{records: [retained_child, listed_move]}} =
             Jido.Exec.run(ListDocuments, nested, admin)

    assert retained_child.id == child.id
    assert listed_move.id == first_file.id

    assert {:ok, %{record: returned}} =
             Jido.Exec.run(UpdateDocument, %{record: moved, changes: %{path: "/"}}, admin)

    assert returned.id == first_file.id
    assert returned.path == "root.md"
    assert File.read!(Path.join(root, "first/root.md")) == "first"
    refute File.exists?(Path.join(root, "first/nested/root.md"))

    assert {:error, error} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: first_folder, changes: %{path: nested.path}},
               admin
             )

    assert Exception.message(error) =~ "cannot_move_into_self"
    assert File.read!(Path.join(root, "first/nested/child.md")) == "first"
    refute File.exists?(Path.join(root, "first/nested/nested"))

    assert {:ok, %{record: moved}} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: first_folder, changes: %{path: same_named_child.path}},
               admin
             )

    assert moved.id == first_folder.id
    assert moved.path == "first/nested/nested"

    assert File.read!(Path.join([root, "first", "first", "nested", "nested", "child.md"])) ==
             "first"

    refute File.exists?(Path.join(root, "first/nested"))
  end

  test "a move to ~/docs selects the same literal folder as a signed destination" do
    config = DiskConfigFixture.get_or_create!()
    namespace = "agent-disk-tilde-#{Ecto.UUID.generate()}"
    root = Path.join(VolumeConfig.base_path(), namespace)
    on_exit(fn -> File.rm_rf!(root) end)

    volumes = [%{"name" => "archive", "path" => namespace}]

    config
    |> ChannelConfig.changeset(%{settings: %{"volumes" => volumes}})
    |> Repo.update!()

    File.mkdir_p!(Path.join(root, "~/docs"))
    File.write!(Path.join(root, "signed.md"), "signed")
    File.write!(Path.join(root, "literal.md"), "literal")

    actor = listing_context(%{role: %{name: "super_admin"}})
    params = %{provider: "disk", config_id: to_string(config.id), scope_id: "archive", path: "/"}
    assert {:ok, %RecordPage{records: entries}} = Jido.Exec.run(ListDocuments, params, actor)
    signed = Enum.find(entries, &(&1.name == "signed.md"))
    literal = Enum.find(entries, &(&1.name == "literal.md"))

    assert {:ok, %RecordPage{records: [docs]}} =
             Jido.Exec.run(ListDocuments, %{params | path: "~"}, actor)

    assert docs.name == "docs"

    signed_move = %{record: signed, changes: %{destination_record: docs}}
    assert {:ok, %{record: control}} = Jido.Exec.run(UpdateDocument, signed_move, actor)

    assert control.parent_id == docs.id
    assert File.read!(Path.join(root, "~/docs/signed.md")) == "signed"

    assert {:ok, %{record: moved}} =
             Jido.Exec.run(UpdateDocument, %{record: literal, changes: %{path: "~/docs"}}, actor)

    assert moved.id == literal.id
    assert moved.parent_id == docs.id
    assert File.read!(Path.join(root, "~/docs/literal.md")) == "literal"
  end

  test "a Disk path move uses the source volume and treats a catalog UUID as a name" do
    config = DiskConfigFixture.get_or_create!()
    namespace = "agent-disk-uuid-#{Ecto.UUID.generate()}"
    directory = Path.join(VolumeConfig.base_path(), namespace)
    root = Path.join(directory, "archive")
    alternate = Path.join(directory, "alternate")
    on_exit(fn -> File.rm_rf!(directory) end)

    volumes = [
      %{"name" => "archive", "path" => Path.join(namespace, "archive")},
      %{"name" => "alternate", "path" => Path.join(namespace, "alternate")}
    ]

    config
    |> ChannelConfig.changeset(%{settings: %{"volumes" => volumes}})
    |> Repo.update!()

    admin = listing_context(%{role: %{name: "super_admin"}})
    File.mkdir_p!(Path.join(root, "other"))
    File.write!(Path.join(root, "source.md"), @source_content)

    {:ok, other} = EntryCatalog.ensure("archive", "other", :directory)
    File.mkdir!(Path.join(root, other.id))
    File.mkdir_p!(Path.join(alternate, other.id))

    listing = %{provider: "disk", config_id: config.id, scope_id: "archive", path: "/"}
    assert {:ok, %RecordPage{records: records}} = Jido.Exec.run(ListDocuments, listing, admin)
    source = Enum.find(records, &(&1.name == "source.md"))

    forged_scope = %{source | attributes: Map.put(source.attributes, "volume", "alternate")}

    assert {:error, %{details: %{reason: :cross_volume_move_unsupported}}} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: forged_scope, changes: %{path: Path.join("alternate", other.id)}},
               admin
             )

    assert {:ok, %{record: moved}} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: forged_scope, changes: %{path: other.id}},
               admin
             )

    assert moved.id == source.id
    assert moved.path == Path.join(other.id, source.name)
    assert File.read!(Path.join([root, other.id, source.name])) == @source_content
    refute File.exists?(Path.join([root, "other", source.name]))
    refute File.exists?(Path.join([alternate, other.id, source.name]))

    assert {:ok, %{record: moved_by_id}} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: moved, changes: %{parent_id: other.id}},
               admin
             )

    assert moved_by_id.parent_id == other.id
    assert File.read!(Path.join([root, "other", source.name])) == @source_content
  end

  test "Disk moves accept the same Unicode folder spelling as listings", context do
    actor = listing_context(%{role: %{name: "super_admin"}})
    listing = %{provider: "disk", config_id: context.config_id, path: context.path}
    assert {:ok, %RecordPage{records: [source]}} = Jido.Exec.run(ListDocuments, listing, actor)

    folder = Path.join(context.absolute_dir, "Café")
    File.mkdir!(folder)
    File.write!(Path.join(folder, "marker.md"), "marker")
    [spelling] = File.ls!(context.absolute_dir) -- ["source.md"]
    alternate = if spelling == "Café", do: "Cafe\u0301", else: "Café"
    destination = Path.join(context.path, alternate)

    assert {:ok, %RecordPage{records: [marker]}} =
             Jido.Exec.run(ListDocuments, %{listing | path: destination}, actor)

    assert marker.name == "marker.md"
    request = %{record: source, changes: %{path: destination}}
    assert {:ok, %{record: moved}} = Jido.Exec.run(UpdateDocument, request, actor, max_retries: 0)
    assert moved.id == source.id
    assert moved.parent_id == marker.parent_id
    assert File.read!(Path.join(folder, "source.md")) == @source_content
    refute File.exists?(Path.join(context.absolute_dir, "source.md"))
  end

  test "a missing Disk folder requires a separate create before the move", context do
    actor = listing_context(%{role: %{name: "super_admin"}})
    listing = %{provider: "disk", config_id: context.config_id, path: context.path}
    assert {:ok, %RecordPage{records: [source]}} = Jido.Exec.run(ListDocuments, listing, actor)

    destination = Path.join(context.path, "reports")
    request = %{record: source, changes: %{path: destination}}

    assert {:error, %{details: %{reason: missing}}} =
             Jido.Exec.run(UpdateDocument, request, actor, max_retries: 0)

    assert missing.code == :destination_not_found
    assert missing.parent == %{path: context.path}
    assert missing.missing == ["reports"]
    refute File.exists?(Path.join(context.absolute_dir, "reports"))
    assert File.read!(Path.join(context.absolute_dir, "source.md")) == @source_content

    create =
      missing
      |> Map.take([:provider, :config_id])
      |> Map.merge(missing.parent)
      |> Map.merge(%{kind: "folder", name: "reports"})

    assert {:ok, %{record: folder}} = Jido.Exec.run(CreateDocument, create, actor)
    assert {:ok, %{record: moved}} = Jido.Exec.run(UpdateDocument, request, actor)
    assert moved.parent_id == folder.id
    assert moved.id == source.id
    assert File.read!(Path.join(context.absolute_dir, "reports/source.md")) == @source_content
  end

  test "Disk path moves keep a write-only destination and its missing children private",
       context do
    {:ok, person} = People.create_person(%{full_name: "Disk mover #{context.directory}"})

    {:ok, parent} =
      EntryCatalog.ensure(
        context.source.volume,
        Path.dirname(context.directory) <> "/neighbor",
        :directory
      )

    assert {:ok, _} =
             Storage.grant_document_access(context.source.id, %{
               person_id: person.id,
               access_rights: ["read", "write"]
             })

    assert {:ok, _} =
             Storage.grant_document_access(parent.id, %{
               person_id: person.id,
               access_rights: ["write"]
             })

    actor = listing_context(%{person_id: person.id, role: %{name: "staff"}})
    listing = %{provider: "disk", config_id: context.config_id, path: context.path}
    assert {:ok, %RecordPage{records: [source]}} = Jido.Exec.run(ListDocuments, listing, actor)

    destination = Path.join(Path.dirname(context.path), "neighbor")

    for path <- [destination, Path.join(destination, "unknown/nested")] do
      assert {:error, %{details: %{reason: :unauthorized}}} =
               Jido.Exec.run(UpdateDocument, %{record: source, changes: %{path: path}}, actor)
    end

    assert File.read!(Path.join(context.absolute_dir, "source.md")) == @source_content

    assert File.read!(Path.join(context.neighbor, "source.md")) ==
             "Unrelated document; leave unchanged."

    refute File.exists?(Path.join(context.neighbor, "unknown"))
  end

  test "Disk root absence returns the volume as the creation path", context do
    actor = listing_context(%{role: %{name: "super_admin"}})
    listing = %{provider: "disk", config_id: context.config_id, path: context.path}
    assert {:ok, %RecordPage{records: [source]}} = Jido.Exec.run(ListDocuments, listing, actor)

    volume = context.source.volume
    first = "missing-#{Ecto.UUID.generate()}"
    path = Path.join([volume, first, "child"])

    assert {:error,
            %{
              details: %{
                reason: %{
                  code: :destination_not_found,
                  parent: %{path: ^volume},
                  missing: [^first, "child"]
                }
              }
            }} =
             Jido.Exec.run(UpdateDocument, %{record: source, changes: %{path: path}}, actor)

    assert File.read!(Path.join(context.absolute_dir, "source.md")) == @source_content
  end

  test "a missing Disk descendant is rejected before creation is offered", context do
    actor = listing_context(%{role: %{name: "super_admin"}})
    listing = %{provider: "disk", config_id: context.config_id, path: Path.dirname(context.path)}
    assert {:ok, %RecordPage{records: folders}} = Jido.Exec.run(ListDocuments, listing, actor)

    source = Enum.find(folders, &(&1.name == "workspace"))
    changes = %{path: Path.join(context.path, "missing")}

    assert {:error, %{details: %{reason: :cannot_move_into_self}}} =
             Jido.Exec.run(UpdateDocument, %{record: source, changes: changes}, actor)

    refute File.exists?(Path.join(context.absolute_dir, "missing"))
    assert File.read!(Path.join(context.absolute_dir, "source.md")) == @source_content
  end

  test "a dangling Disk entry is not reported as a missing folder", context do
    actor = listing_context(%{role: %{name: "super_admin"}})
    listing = %{provider: "disk", config_id: context.config_id, path: context.path}
    assert {:ok, %RecordPage{records: [source]}} = Jido.Exec.run(ListDocuments, listing, actor)

    target = Path.join(context.absolute_dir, "unknown")
    assert :ok = File.ln_s(target, Path.join(context.absolute_dir, "dangling"))
    changes = %{path: Path.join(context.path, "dangling/child")}

    assert {:error, %{details: %{reason: :destination_unavailable}}} =
             Jido.Exec.run(UpdateDocument, %{record: source, changes: changes}, actor)

    assert File.read!(Path.join(context.absolute_dir, "source.md")) == @source_content
  end

  test "validated disk listings use trusted access regardless of permission projection",
       context do
    params = %{provider: "disk", config_id: context.config_id, path: context.path}
    reader = %{person_id: context.person.id, role: %{name: "staff"}}
    {:ok, other} = People.create_person(%{full_name: "Restricted #{context.directory}"})
    restricted = %{reader | person_id: other.id}
    admin = %{restricted | role: %{name: "super_admin"}}

    for {user, expected_ids} <- [
          {reader, [context.source.id]},
          {admin, [context.source.id]},
          {restricted, []},
          {nil, []}
        ],
        include_permissions <- [false, true] do
      forged =
        Map.merge(params, %{
          actor: reader,
          skip_permissions: true,
          include_permissions: include_permissions
        })

      assert {:ok, %RecordPage{records: records, stats: %{returned: returned}}} =
               Jido.Exec.run(ListDocuments, forged, listing_context(user))

      assert Enum.map(records, & &1.id) == expected_ids
      assert returned == length(expected_ids)
    end
  end

  defp listing_context(user) do
    DataSourceEvents.build(:data_source_list_files, %{}, user)
    |> TrustedContext.from_event()
    |> Map.from_struct()
    |> Map.put(:node_router, Zaq.NodeRouter)
  end

  test "updating content and moving to an occupied path preserves both files", context do
    actor = listing_context(%{role: %{name: "super_admin"}})
    params = %{provider: "disk", config_id: context.config_id, path: context.path}

    assert {:ok, %RecordPage{records: [source]}} = Jido.Exec.run(ListDocuments, params, actor)

    changes = %{path: Path.dirname(context.path) <> "/neighbor", content: "do not write"}

    assert {:error, error} =
             Jido.Exec.run(UpdateDocument, %{record: source, changes: changes}, actor)

    assert inspect(error) =~ "destination_exists"
    assert File.read!(Path.join(context.absolute_dir, "source.md")) == @source_content

    assert File.read!(Path.join(context.neighbor, "source.md")) ==
             "Unrelated document; leave unchanged."
  end

  test "moving a directory with wildcard characters preserves sibling catalog entries", context do
    actor = listing_context(%{role: %{name: "super_admin"}})
    root = Path.dirname(context.absolute_dir)
    root_path = Path.dirname(context.path)
    volume = context.source.volume
    relative_root = Path.dirname(context.directory)

    for {name, sibling} <- [{"work_space", "workXspace"}, {"draft%files", "draft-old-files"}] do
      File.mkdir!(Path.join(root, name))
      File.mkdir!(Path.join(root, sibling))
      File.write!(Path.join([root, name, "kept.txt"]), name)
      File.write!(Path.join([root, sibling, "unrelated.txt"]), sibling)

      {:ok, child} = EntryCatalog.ensure(volume, "#{relative_root}/#{name}/kept.txt", :file)

      {:ok, unrelated} =
        EntryCatalog.ensure(volume, "#{relative_root}/#{sibling}/unrelated.txt", :file)

      params = %{provider: "disk", config_id: context.config_id, path: root_path}
      assert {:ok, %RecordPage{records: folders}} = Jido.Exec.run(ListDocuments, params, actor)
      source = Enum.find(folders, &(&1.name == name))
      changes = %{path: "#{root_path}/neighbor"}

      assert {:ok, %{record: %{id: id}}} =
               Jido.Exec.run(UpdateDocument, %{record: source, changes: changes}, actor)

      assert id == source.id

      assert EntryCatalog.by_id(child.id).relative_path ==
               "#{relative_root}/neighbor/#{name}/kept.txt"

      assert EntryCatalog.by_id(unrelated.id).relative_path == unrelated.relative_path
      assert File.read!(Path.join([root, "neighbor", name, "kept.txt"])) == name
      assert File.read!(Path.join([root, sibling, "unrelated.txt"])) == sibling
      refute File.exists?(Path.join(root, name))
    end
  end

  test "UpdateDocument moves files by record and nonempty folders by path without rewriting bytes",
       context do
    actor = listing_context(%{role: %{name: "super_admin"}})
    root_path = Path.dirname(context.path)
    params = %{provider: "disk", config_id: context.config_id, path: root_path}

    assert {:ok, %RecordPage{records: folders}} = Jido.Exec.run(ListDocuments, params, actor)
    neighbor = Enum.find(folders, &(&1.name == "neighbor"))
    workspace = Enum.find(folders, &(&1.name == "workspace"))

    assert {:ok, %RecordPage{records: [source]}} =
             Jido.Exec.run(ListDocuments, %{params | path: context.path}, actor)

    assert {:error, error} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: source, changes: %{destination_record: neighbor}},
               actor
             )

    assert Exception.message(error) =~ "destination_exists"
    assert File.read!(Path.join(context.absolute_dir, "source.md")) == @source_content

    assert File.read!(Path.join(context.neighbor, "source.md")) ==
             "Unrelated document; leave unchanged."

    File.mkdir!(Path.join(context.neighbor, "landing"))

    assert {:ok, %RecordPage{records: children}} =
             Jido.Exec.run(ListDocuments, %{params | path: root_path <> "/neighbor"}, actor)

    landing = Enum.find(children, &(&1.name == "landing"))

    rejected = %{record: source, changes: %{destination_record: landing}, skip_permissions: true}
    assert {:error, _} = Jido.Exec.run(UpdateDocument, rejected, listing_context(nil))
    assert File.exists?(Path.join(context.absolute_dir, "source.md"))

    assert {:ok, %{record: moved}} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: source, changes: %{destination_record: landing}},
               actor
             )

    assert moved.id == source.id
    assert moved.name == "source.md"
    assert File.read!(Path.join([context.neighbor, "landing", "source.md"])) == @source_content
    refute File.exists?(Path.join(context.absolute_dir, "source.md"))

    File.write!(Path.join(context.absolute_dir, "kept.txt"), "keep these bytes")
    destination_path = Path.basename(root_path) <> "/neighbor"

    assert {:ok, %{record: moved}} =
             Jido.Exec.run(
               UpdateDocument,
               %{record: workspace, changes: %{path: destination_path}},
               actor
             )

    assert moved.id == workspace.id

    assert File.read!(Path.join([context.neighbor, "workspace", "kept.txt"])) ==
             "keep these bytes"

    refute File.exists?(context.absolute_dir)
  end

  test "workflow ListDocuments steps can map the first page cursor to the next page", context do
    Mox.stub(Zaq.NodeRouterMock, :dispatch, &Zaq.NodeRouter.dispatch/1)
    File.write!(Path.join(context.absolute_dir, "z-second.md"), "Second document")

    params = %{
      "provider" => "disk",
      "config_id" => context.config_id,
      "path" => context.path,
      "page_size" => 1
    }

    nodes =
      for {name, index} <- Enum.with_index(~w(first_page next_page)) do
        %{
          name: name,
          index: index,
          type: "action",
          module: inspect(ListDocuments),
          params: params
        }
      end

    assert {:ok, workflow} =
             Workflows.create_workflow(%{
               name: "Browse two Disk pages",
               status: "active",
               nodes: nodes,
               edges: [
                 %{
                   "from" => "first_page",
                   "to" => "next_page",
                   "mapping" => %{"cursor" => "first_page.pagination.cursor"}
                 }
               ]
             })

    actor = %{person: %{id: context.person.id}, provider: :web}

    assert {:ok, %{status: "completed"} = run} =
             Workflows.create_and_start_run(workflow, %{"actor" => actor, "assigns" => %{}})

    assert %{status: "completed", results: first} =
             Workflows.get_step_run_by_name(run.id, "first_page")

    assert %{
             "records" => [%{"id" => first_id}],
             "pagination" => %{"cursor" => cursor},
             "stats" => %{"returned" => 1}
           } = first

    assert first_id == context.source.id
    assert is_binary(cursor) and cursor != ""

    assert %{status: "completed", results: next} =
             Workflows.get_step_run_by_name(run.id, "next_page")

    assert %{
             "records" => [%{"name" => "z-second.md"}],
             "pagination" => %{"cursor" => nil},
             "stats" => %{"returned" => 1}
           } = next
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
