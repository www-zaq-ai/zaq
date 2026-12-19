defmodule Zaq.Channels.GoogleDriveSourceAncestryTest do
  use Zaq.DataCase, async: false

  alias Jido.Connect.Google.Drive.Normalizer
  alias Zaq.Accounts.People
  alias Zaq.Channels.{DataSourceBridge, JidoConnectBridge}
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.{ChannelConfig, Connect}
  alias Zaq.Engine.DataSources.ResourceCatalog
  alias Zaq.Event
  alias Zaq.NodeRouter

  defmodule MetadataConnector do
    def actions(_integration),
      do:
        {:ok,
         [
           %{
             id: "google.drive.file.get",
             resource: :file,
             verb: :get,
             auth_profiles: [:user],
             input: [%{name: :fields}]
           },
           %{
             id: "google.drive.permissions.list",
             resource: :permission,
             verb: :list,
             auth_profiles: [:user],
             input: [%{name: :fields}]
           }
         ]}

    def invoke(_integration, "google.drive.file.get", params, _opts) do
      file_id = Map.get(params, :file_id) || Map.get(params, "file_id")
      send(self(), {:metadata_read, file_id, params})

      read_number = Process.get({__MODULE__, file_id}, 0)
      Process.put({__MODULE__, file_id}, read_number + 1)

      raw =
        case Process.get({__MODULE__, :files}, %{})[file_id] do
          versions when is_list(versions) ->
            Enum.at(versions, min(read_number, length(versions) - 1))

          single ->
            single
        end

      case raw do
        nil -> {:error, :not_found}
        raw -> with {:ok, file} <- Normalizer.file(raw), do: {:ok, %{file: file}}
      end
    end

    def invoke(_integration, "google.drive.permissions.list", params, _opts) do
      id = Map.get(params, :file_id) || Map.get(params, "file_id")
      send(self(), {:permission_read, id, params})
      pages = Process.get({__MODULE__, :permissions}, %{})
      token = Map.get(params, :page_token) || Map.get(params, "page_token")

      case Map.get(pages, {id, token}, default_permissions(id, token)) do
        :missing -> {:error, :not_found}
        {:error, reason} -> {:error, reason}
        {permissions, next_token} -> normalized_page(permissions, next_token)
        permissions -> normalized_page(permissions, nil)
      end
    end

    defp default_permissions(_id, token) when not is_nil(token), do: :missing

    defp default_permissions(id, nil) do
      file = Process.get({__MODULE__, :files}, %{})[id]
      file = if is_list(file), do: List.last(file), else: file
      if is_map(file), do: Map.get(file, "permissions", []), else: []
    end

    defp normalized_page(permissions, token) when is_list(permissions) do
      with {:ok, normalized} <- normalize_permissions(permissions) do
        {:ok, %{permissions: normalized, next_page_token: token}}
      end
    end

    defp normalized_page(_, _), do: {:ok, %{permissions: :invalid}}

    defp normalize_permissions(permissions) do
      Enum.reduce_while(permissions, {:ok, []}, fn permission, {:ok, records} ->
        case Normalizer.permission(permission) do
          {:ok, record} -> {:cont, {:ok, [Map.from_struct(record) | records]}}
          error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, records} -> {:ok, Enum.reverse(records)}
        error -> error
      end
    end
  end

  setup do
    keys = [
      :channels,
      :jido_connect_bridge_jido_connect_module,
      :jido_connect_bridge_catalog_module
    ]

    original = Map.new(keys, &{&1, Application.get_env(:zaq, &1)})

    Application.put_env(:zaq, :channels, %{
      google_drive: %{bridge: JidoConnectBridge, integration: MetadataConnector}
    })

    Application.put_env(:zaq, :jido_connect_bridge_jido_connect_module, MetadataConnector)

    Application.put_env(
      :zaq,
      :jido_connect_bridge_catalog_module,
      Zaq.Test.Channels.CatalogAdapterStub
    )

    on_exit(fn ->
      Enum.each(original, fn {key, value} ->
        if is_nil(value),
          do: Application.delete_env(:zaq, key),
          else: Application.put_env(:zaq, key, value)
      end)
    end)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: "ancestry-#{System.unique_integer([:positive])}",
        provider: "google_drive",
        kind: "data_source",
        enabled: true,
        settings: %{}
      })
      |> Repo.insert!()

    {:ok, credential} =
      Connect.create_credential(%{
        name: "ancestry-credential-#{config.id}",
        provider: "google_drive",
        auth_kind: "oauth2",
        request_format: "bearer",
        user_level: false,
        metadata: %{},
        client_id: "client",
        client_secret: "secret",
        scopes: ["https://www.googleapis.com/auth/drive.metadata.readonly"]
      })

    config =
      config
      |> ChannelConfig.changeset(%{
        "settings" => %{"connect" => %{"credential_id" => Integer.to_string(credential.id)}}
      })
      |> Repo.update!()

    {:ok, _grant} =
      Connect.issue_grant(%{
        credential_id: credential.id,
        auth_kind: "oauth2",
        resource_type: "data_source",
        resource_id: config.id,
        owner_type: "org",
        owner_id: nil,
        request_format: "bearer",
        metadata: %{},
        status: "active",
        access_token: "access-token",
        refresh_token: "refresh-token",
        scopes: ["https://www.googleapis.com/auth/drive.metadata.readonly"]
      })

    files = %{
      "root" => file("root-native", [], "application/vnd.google-apps.folder"),
      "root-native" => file("root-native", [], "application/vnd.google-apps.folder"),
      "folder" => file("folder", ["root-native"], "application/vnd.google-apps.folder"),
      "document" => file("document", ["folder"])
    }

    Process.put({MetadataConnector, :files}, files)

    {:ok, person} =
      People.create_person(%{full_name: "Ancestry reader", email: "reader@example.test"})

    %{config: config, files: files, person: person}
  end

  defp file(id, parents, mime \\ "application/pdf") do
    %{
      "id" => id,
      "name" => id,
      "mimeType" => mime,
      "parents" => parents,
      "trashed" => false,
      "permissions" => [
        %{
          "id" => "reader",
          "type" => "user",
          "role" => "reader",
          "emailAddress" => "reader@example.test"
        }
      ]
    }
  end

  defp request(config, file_id \\ "document", params \\ %{}, context \\ %{}) do
    DataSourceBridge.source_ancestry(
      "google_drive",
      Map.merge(%{"config_id" => config.id, "file_id" => file_id}, params),
      context
    )
  end

  defp routed_request(config, file_id, actor \\ nil) do
    Event.new(
      %{provider: "google_drive", params: %{"config_id" => config.id, "file_id" => file_id}},
      :channels,
      actor: actor,
      opts: [action: :data_source_ancestry, confidential: true]
    )
    |> NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  test "routed owner proof projects complete native edges after authorization and sealing", %{
    config: config,
    person: person
  } do
    Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")

    event =
      Event.new(
        %{
          provider: "google_drive",
          params: %{
            "config_id" => config.id,
            "file_id" => "document",
            "fields" => "id",
            "supports_all_drives" => false,
            "skip_permissions" => true,
            "nodes" => [%{native_id: "forged"}]
          }
        },
        :channels,
        actor: %{person_id: person.id},
        opts: [action: :data_source_ancestry, confidential: true]
      )

    assert %Event{response: {:ok, proof}} = NodeRouter.dispatch(event)
    refute_received {:node_router_event, %Event{request: %{nodes: _}}}

    assert proof.resource == %{
             provider: "google_drive",
             config_id: to_string(config.id),
             provider_record_id: "document"
           }

    assert proof.record.id == "document"
    assert proof.record.kind == :file
    assert proof.record.parent_ids == ["folder"]
    assert proof.record.attributes["parent_revision"] == proof.parent_revision
    assert {:ok, claims} = Provenance.verify_source(proof.record)
    assert claims["parent_revision"] == proof.parent_revision
    assert Enum.map(proof.nodes, & &1.native_id) == ["document", "folder", "root-native"]

    assert {:ok, rows} =
             ResourceCatalog.lookup_nodes(
               "google_drive",
               config.id,
               ["document", "folder", "root-native"],
               skip_permissions: true
             )

    assert length(rows) == 3
    assert Enum.any?(rows, &(&1.native_id == "folder" and &1.parent_ids == ["root-native"]))
    assert Enum.any?(rows, &(&1.native_id == "root-native" and &1.root == true))

    for _ <- 1..8 do
      assert_receive {:metadata_read, id, params}
      fields = Map.get(params, :fields) || Map.get(params, "fields")
      assert String.contains?(fields, "parents")
      assert String.contains?(fields, "driveId")

      if id == "document" do
        assert String.contains?(fields, "permissions(")
      else
        refute String.contains?(fields, "permissions(")
      end

      assert Map.get(params, :supports_all_drives) == true or
               Map.get(params, "supports_all_drives") == true
    end

    refute_receive {:metadata_read, _, _}
  end

  test "nil principal and request bypass cannot write an ancestry catalog", %{
    config: config,
    files: files
  } do
    Process.put({MetadataConnector, :files}, put_in(files["document"]["permissions"], []))
    assert {:error, :unauthorized} = request(config, "document", %{"skip_permissions" => true})

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )
  end

  test "a missing ancestor refuses proof and never projects a partial graph", %{
    config: config,
    files: files
  } do
    Process.put({MetadataConnector, :files}, Map.delete(files, "folder"))
    assert {:error, :hierarchy_unavailable} = request(config)

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )
  end

  test "oversized native ID fails before metadata I/O", %{config: config} do
    assert {:error, :hierarchy_unavailable} = request(config, String.duplicate("a", 2049))
    refute_received {:metadata_read, _, _}
  end

  test "too many direct parents returns the typed hierarchy limit without projecting", %{
    config: config,
    files: files
  } do
    parents = Enum.map(1..257, &"parent-#{&1}")
    Process.put({MetadataConnector, :files}, put_in(files["document"]["parents"], parents))

    assert {:error, :hierarchy_limit} = request(config)

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )
  end

  test "authenticated reader resolves a folder and literal personal-root alias with canonical identity",
       %{
         config: config,
         person: person
       } do
    for {requested, canonical, parents, root?} <- [
          {"folder", "folder", ["root-native"], false},
          {"root", "root-native", [], true}
        ] do
      assert {:ok, proof} = routed_request(config, requested, %{person_id: person.id})
      assert proof.resource.provider_record_id == canonical
      assert proof.resource.config_id == to_string(config.id)
      assert proof.record.id == canonical
      assert proof.record.kind == :folder
      assert proof.record.parent_ids == parents
      assert proof.record.attributes["parent_revision"] == proof.parent_revision
      assert {:ok, claims} = Provenance.verify_source(proof.record)
      assert claims["provider_record_id"] == canonical
      assert claims["parent_ids"] == parents
      assert claims["parent_revision"] == proof.parent_revision

      assert {:ok, [row]} =
               ResourceCatalog.lookup_nodes("google_drive", config.id, [canonical],
                 skip_permissions: true
               )

      assert row.root == root?
      assert row.kind == "folder"
      assert row.parent_ids == parents
    end

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["root", "document"],
               skip_permissions: true
             )
  end

  test "public-only ACL does not authorize a nil caller on ancestry or get_file", %{
    config: config,
    files: files
  } do
    public_permission = %{"id" => "public", "type" => "anyone", "role" => "reader"}
    files = put_in(files["folder"]["permissions"], [public_permission])
    Process.put({MetadataConnector, :files}, files)

    assert {:error, :unauthorized} = routed_request(config, "folder")

    assert {:error, :unauthorized} =
             DataSourceBridge.get_file("google_drive", %{
               "config_id" => config.id,
               "file_id" => "folder"
             })

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["folder"],
               skip_permissions: true
             )
  end

  test "native anyone permission is a signed canonical public principal, without nil-actor bypass",
       %{
         config: config,
         files: files
       } do
    public_permission = %{"id" => "native-public", "type" => "anyone", "role" => "reader"}

    Process.put(
      {MetadataConnector, :files},
      Map.update!(files, "document", &Map.delete(&1, "permissions"))
    )

    Process.put({MetadataConnector, :permissions}, %{{"document", nil} => [public_permission]})

    params = %{"include_permissions" => true}
    assert {:error, :unauthorized} = request(config, "document", params)
    assert {:ok, proof} = request(config, "document", params, %{skip_permissions: true})
    assert [permission] = proof.record.permissions
    assert permission.id == "native-public"
    assert permission.kind == :permission
    assert permission.attributes["type"] == "public"
    assert permission.attributes["principal_type"] == "public"
    assert permission.attributes["access_rights"] == ["read"]
    assert permission.raw.type == "anyone"

    assert {:ok, _claims} = Provenance.verify_source(proof.record)

    assert %{"state" => "loaded", "entries" => [entry]} =
             Provenance.permission_projection(proof.record.permissions)

    assert entry["principal"]["type"] == "public"

    changed_permission = %{
      permission
      | attributes: Map.put(permission.attributes, "principal_type", "anyone")
    }

    assert {:error, :record_provenance_mismatch} =
             Provenance.verify_source(%{proof.record | permissions: [changed_permission]})
  end

  test "deleted public permissions cannot authorize a nil principal", %{
    config: config,
    files: files
  } do
    revoked_public = %{
      "id" => "revoked",
      "type" => "anyone",
      "role" => "reader",
      "deleted" => true
    }

    files = put_in(files["folder"]["permissions"], [revoked_public])
    Process.put({MetadataConnector, :files}, files)

    assert {:error, :unauthorized} = request(config, "folder")

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["folder"],
               skip_permissions: true
             )
  end

  test "a failed real Engine projection never returns a usable proof or modifies cached rows", %{
    config: config,
    person: person,
    files: files
  } do
    context = %{actor: %{person_id: person.id}}
    assert {:ok, _} = request(config, "document", %{}, context)

    assert {:ok, before_rows} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document", "folder"],
               skip_permissions: true
             )

    Repo.query!("""
    ALTER TABLE data_source_resources
      ADD CONSTRAINT source_ancestry_reject_folder_#{config.id}
      CHECK (config_id <> #{config.id} OR native_id <> 'folder') NOT VALID
    """)

    changed_files =
      files
      |> Map.put(
        "a-new-parent",
        file("a-new-parent", ["root-native"], "application/vnd.google-apps.folder")
      )
      |> put_in(["document", "parents"], ["a-new-parent", "folder"])

    Process.put({MetadataConnector, :files}, changed_files)

    try do
      assert {:error, %Ecto.ConstraintError{}} = request(config, "document", %{}, context)

      assert {:ok, after_rows} =
               ResourceCatalog.lookup_nodes(
                 "google_drive",
                 config.id,
                 ["a-new-parent", "document", "folder"],
                 skip_permissions: true
               )

      assert Enum.map(after_rows, &{&1.native_id, &1.parent_ids, &1.revision}) ==
               Enum.map(before_rows, &{&1.native_id, &1.parent_ids, &1.revision})
    after
      Repo.query!("""
      ALTER TABLE data_source_resources DROP CONSTRAINT source_ancestry_reject_folder_#{config.id}
      """)
    end
  end

  test "two persisted configurations keep identical native IDs in separate scopes", %{
    config: first,
    person: person
  } do
    second =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        provider: "google_drive",
        kind: "data_source",
        name: "ancestry-second-#{first.id}",
        enabled: true,
        settings: first.settings
      })
      |> Repo.insert!()

    credential_id = first.settings["connect"]["credential_id"] |> String.to_integer()

    {:ok, _} =
      Connect.issue_grant(%{
        credential_id: credential_id,
        auth_kind: "oauth2",
        resource_type: "data_source",
        resource_id: second.id,
        owner_type: "org",
        owner_id: nil,
        request_format: "bearer",
        metadata: %{},
        status: "active",
        access_token: "access-token",
        refresh_token: "refresh-token",
        scopes: ["https://www.googleapis.com/auth/drive.metadata.readonly"]
      })

    context = %{actor: %{person_id: person.id}}
    assert {:ok, first_proof} = request(first, "document", %{}, context)
    assert {:ok, second_proof} = request(second, "document", %{}, context)
    assert first_proof.resource.config_id != second_proof.resource.config_id

    assert {:ok, [_]} =
             ResourceCatalog.lookup_nodes("google_drive", first.id, ["document"],
               skip_permissions: true
             )

    assert {:ok, [_]} =
             ResourceCatalog.lookup_nodes("google_drive", second.id, ["document"],
               skip_permissions: true
             )
  end

  test "shared root and every direct parent are retained as native branches", %{
    config: config,
    person: person,
    files: files
  } do
    drive = "drive-native"

    shared = %{
      drive => Map.put(file(drive, [], "application/vnd.google-apps.folder"), "driveId", drive),
      "left" =>
        Map.put(file("left", [drive], "application/vnd.google-apps.folder"), "driveId", drive),
      "right" =>
        Map.put(file("right", [drive], "application/vnd.google-apps.folder"), "driveId", drive),
      "document" => Map.put(file("document", ["right", "left"]), "driveId", drive)
    }

    Process.put({MetadataConnector, :files}, Map.merge(files, shared))
    assert {:ok, proof} = request(config, "document", %{}, %{actor: %{person_id: person.id}})
    assert proof.record.parent_ids == ["left", "right"]
    assert Enum.map(proof.nodes, & &1.native_id) == ["document", drive, "left", "right"]

    assert {:ok, rows} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )

    assert hd(rows).parent_ids == ["left", "right"]
  end

  test "revalidation catches a parent move and never writes stale edges", %{
    config: config,
    person: person,
    files: files
  } do
    moved = put_in(files["document"]["parents"], ["other-parent"])

    Process.put(
      {MetadataConnector, :files},
      Map.put(files, "document", [files["document"], moved])
    )

    assert {:error, :hierarchy_unavailable} =
             request(config, "document", %{}, %{actor: %{person_id: person.id}})

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )
  end

  test "provider outage after successful projection never produces a cached proof", %{
    config: config,
    person: person,
    files: files
  } do
    context = %{actor: %{person_id: person.id}}
    assert {:ok, _} = request(config, "document", %{}, context)
    Process.put({MetadataConnector, :files}, Map.delete(files, "folder"))
    assert {:error, :hierarchy_unavailable} = request(config, "document", %{}, context)

    assert {:ok, [_]} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )
  end

  test "current target ACL is used rather than the initial read", %{
    config: config,
    person: person,
    files: files
  } do
    revoked = Map.put(files["document"], "permissions", [])

    Process.put(
      {MetadataConnector, :files},
      Map.put(files, "document", [files["document"], revoked])
    )

    assert {:error, :unauthorized} =
             request(config, "document", %{}, %{actor: %{person_id: person.id}})

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )
  end

  test "omitted metadata permissions still load the explicit target permission page", %{
    config: config,
    person: person,
    files: files
  } do
    Process.put(
      {MetadataConnector, :files},
      Map.update!(files, "document", &Map.delete(&1, "permissions"))
    )

    Process.put({MetadataConnector, :permissions}, %{
      {"document", nil} => files["document"]["permissions"]
    })

    assert {:ok, proof} = request(config, "document", %{}, %{actor: %{person_id: person.id}})
    assert Enum.map(proof.record.permissions, & &1.id) == ["reader"]
    assert_receive {:permission_read, "document", params}
    assert Map.get(params, :supports_all_drives) == true
    assert Map.get(params, :fields) =~ "nextPageToken"
    refute_receive {:permission_read, "folder", _}
  end

  test "all permission pages are needed before the reader can access a proof", %{
    config: config,
    person: person
  } do
    Process.put({MetadataConnector, :permissions}, %{
      {"document", nil} =>
        {[
           %{
             "id" => "other",
             "type" => "user",
             "role" => "writer",
             "emailAddress" => "other@example.test"
           }
         ], "second"},
      {"document", "second"} => [
        %{
          "id" => "reader",
          "type" => "user",
          "role" => "reader",
          "emailAddress" => "reader@example.test"
        }
      ]
    })

    assert {:ok, proof} = request(config, "document", %{}, %{actor: %{person_id: person.id}})
    assert Enum.map(proof.record.permissions, & &1.id) == ["other", "reader"]
    assert_receive {:permission_read, "document", first}
    assert Map.get(first, :page_size) == 100
    assert_receive {:permission_read, "document", second}
    assert Map.get(second, :page_token) == "second"
    assert Map.get(second, :supports_all_drives) == true
  end

  test "failure or repeated page token refuses the proof before projection", %{
    config: config,
    person: person
  } do
    context = %{actor: %{person_id: person.id}}

    for second <- [{:error, :not_found}, {[], "second"}] do
      Process.put({MetadataConnector, :permissions}, %{
        {"document", nil} =>
          {[
             %{
               "id" => "reader",
               "type" => "user",
               "role" => "reader",
               "emailAddress" => "reader@example.test"
             }
           ], "second"},
        {"document", "second"} => second
      })

      assert {:error, :source_permissions_unavailable} = request(config, "document", %{}, context)

      assert {:ok, []} =
               ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
                 skip_permissions: true
               )
    end
  end

  test "trusted metadata-only graph does not claim a loaded ACL", %{config: config} do
    assert {:ok, proof} = request(config, "document", %{}, %{skip_permissions: true})
    assert proof.record.permissions == nil
    assert {:ok, _claims} = Provenance.verify_source(proof.record)
    assert Provenance.permission_projection(proof.record.permissions)["state"] == "not_loaded"
    refute_receive {:permission_read, _, _}
  end

  test "disabled source refuses before reading metadata or projecting", %{config: config} do
    config |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()
    assert {:error, {:channel_disabled, "google_drive"}} = request(config)
    refute_received {:metadata_read, _, _}
  end

  test "Engine projection demands trusted confidential opts and valid scoped nodes", %{
    config: config
  } do
    root = %{
      native_id: "root",
      kind: "folder",
      parent_ids: [],
      root: true,
      complete: true,
      revision: "r1"
    }

    valid_request = %{provider: "google_drive", config_id: config.id, nodes: [root]}

    for opts <- [[], [confidential: true], [skip_permissions: true]] do
      event =
        Event.new(valid_request, :engine, opts: [action: :project_data_source_resources] ++ opts)

      assert {:error, :unauthorized} = NodeRouter.dispatch(event).response
    end

    event =
      Event.new(valid_request, :engine,
        actor: %{skip_permissions: true},
        opts: [action: :project_data_source_resources, confidential: true]
      )

    assert {:error, :unauthorized} = NodeRouter.dispatch(event).response

    node = %{
      native_id: "document",
      kind: "file",
      parent_ids: [],
      root: false,
      complete: true,
      revision: "r1"
    }

    request = %{
      provider: "google_drive",
      config_id: config.id,
      nodes: [node],
      skip_permissions: true,
      confidential: true
    }

    for opts <- [[], [confidential: true], [skip_permissions: true]] do
      event = Event.new(request, :engine, opts: [action: :project_data_source_resources] ++ opts)
      assert {:error, _} = NodeRouter.dispatch(event).response
    end

    smuggled =
      Event.new(request, :engine,
        opts: [action: :project_data_source_resources, confidential: true, skip_permissions: true]
      )

    assert {:error, :invalid_request} = NodeRouter.dispatch(smuggled).response

    malformed = %{
      provider: "google_drive",
      config_id: config.id,
      nodes: [
        %{node | kind: "folder", root: true},
        %{node | native_id: "bad", parent_ids: nil}
      ]
    }

    event =
      Event.new(malformed, :engine,
        opts: [action: :project_data_source_resources, confidential: true, skip_permissions: true]
      )

    assert {:error, _} = NodeRouter.dispatch(event).response

    assert {:ok, []} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document", "bad"],
               skip_permissions: true
             )
  end
end
