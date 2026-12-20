defmodule Zaq.ResourcePolicies.GoogleDriveSourceResolutionTest do
  use Zaq.DataCase, async: false

  alias Jido.Connect.Google.Drive.Normalizer
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Channels.JidoConnectBridge
  alias Zaq.Engine.Actions.ResourcePolicies.{Create, Read, Update}
  alias Zaq.Engine.{ChannelConfig, Connect, DataSources}
  alias Zaq.Engine.DataSources.ResourceCatalog
  alias Zaq.Engine.Resources.Query
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.ResourcePolicies.{ResourceRef, SourceResolver, VisibilityGrant}
  alias Zaq.System, as: SystemConfig

  defmodule MetadataConnector do
    def actions(_),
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

    def invoke(_, "google.drive.file.get", params, _) do
      id = Map.get(params, :file_id) || Map.get(params, "file_id")
      send(self(), {:read_metadata, id})

      case Process.get({__MODULE__, :files}, %{})[id] do
        nil -> {:error, :not_found}
        raw -> with {:ok, file} <- Normalizer.file(raw), do: {:ok, %{file: file}}
      end
    end

    def invoke(_, "google.drive.permissions.list", params, _) do
      id = Map.get(params, :file_id) || Map.get(params, "file_id")
      file = Process.get({__MODULE__, :files}, %{})[id]

      with true <- is_map(file),
           {:ok, permissions} <- normalize_permissions(Map.get(file, "permissions", [])) do
        {:ok, %{permissions: permissions}}
      else
        _ -> {:error, :not_found}
      end
    end

    defp normalize_permissions(permissions) do
      Enum.reduce_while(permissions, {:ok, []}, fn raw, {:ok, records} ->
        case Normalizer.permission(raw) do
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
      google_drive: %{bridge: JidoConnectBridge, integration: MetadataConnector},
      sharepoint: %{bridge: JidoConnectBridge, integration: MetadataConnector}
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
        name: Ecto.UUID.generate(),
        provider: "google_drive",
        kind: "data_source",
        enabled: true,
        settings: %{}
      })
      |> Repo.insert!()

    {:ok, credential} =
      Connect.create_credential(%{
        name: "policy-drive-#{config.id}",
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
        "settings" => %{"connect" => %{"credential_id" => to_string(credential.id)}}
      })
      |> Repo.update!()

    {:ok, _} =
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

    Process.put({MetadataConnector, :files}, %{
      "root" => file("root-native", [], true),
      "root-native" => file("root-native", [], true),
      "folder" => file("folder", ["root-native"], true),
      "document" => file("document", ["folder"], false)
    })

    %{config: config, context: %{skip_permissions: true}}
  end

  test "owner graph supplies independent folder inheritance, not catalog guesses", %{
    config: config,
    context: context
  } do
    {:ok, target} = ResourceRef.data_source("google_drive", config.id, "document")
    {:ok, folder} = ResourceRef.data_source("google_drive", config.id, "folder")
    policy(folder, 7, nil)

    assert {:ok, result} = SourceResolver.resolve(target, context)
    assert result.classification_level == 7
    assert result.clearance_level == 0
    assert result.sources.classification_level == [folder]
    assert is_binary(result.parent_revision)

    Process.put(
      {MetadataConnector, :files},
      Map.delete(Process.get({MetadataConnector, :files}), "folder")
    )

    assert {:error, :hierarchy_unavailable} = SourceResolver.resolve(target, context)
    assert_received {:read_metadata, "document"}
  end

  test "different exact configuration does not borrow an existing source", %{
    config: config,
    context: context
  } do
    {:ok, other} = ResourceRef.data_source("google_drive", config.id + 100_000, "document")
    assert match?({:error, _}, SourceResolver.resolve(other, context))
    {:ok, sharepoint} = ResourceRef.data_source("sharepoint", config.id, "document")
    assert match?({:error, _}, SourceResolver.resolve(sharepoint, context))
  end

  test "type-wide policy visibility counts only the owner-verified Drive kind", %{config: config} do
    {:ok, file_ref} = ResourceRef.data_source("google_drive", config.id, "document")
    {:ok, folder_ref} = ResourceRef.data_source("google_drive", config.id, "folder")
    policy(file_ref, 6, 9)
    policy(folder_ref, 7, nil)
    {:ok, team} = People.create_team(%{name: "Drive file policy viewers"})
    {:ok, viewer} = People.create_person(%{full_name: "Drive policy viewer", team_ids: [team.id]})

    %VisibilityGrant{}
    |> VisibilityGrant.changeset(%{
      scope: :resource_type,
      resource_type: "source_file",
      team_id: team.id
    })
    |> Repo.insert!()

    params = %{mode: "query", resource_type: "resource_policy", limit: 1}
    context = %{actor: %{person: %{id: viewer.id}}}
    {type, id} = file_ref
    expected = %{resource_type: type, resource_id: id, classification_level: 6}
    assert {:ok, %{total_count: 1, resources: [^expected]}} = Query.execute(params, context)

    assert {:ok, %{total_count: 1, resources: []}} =
             Query.execute(Map.put(params, :offset, 1), context)

    files = Process.get({MetadataConnector, :files})
    Process.put({MetadataConnector, :files}, Map.delete(files, "folder"))
    assert {:error, :policy_query_unavailable} = Query.execute(params, context)
  end

  test "an enabled SharePoint route is explicitly unsupported, never defaulted", %{
    context: context
  } do
    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: Ecto.UUID.generate(),
        provider: "sharepoint",
        kind: "data_source",
        enabled: true
      })
      |> Repo.insert!()

    {:ok, source} = ResourceRef.data_source("sharepoint", config.id, "document")
    assert {:error, :unsupported} = SourceResolver.resolve(source, context)
  end

  test "a nil principal cannot use source ACL, while the actual source reader can", %{
    config: config
  } do
    {:ok, target} = ResourceRef.data_source("google_drive", config.id, "document")
    assert {:error, :unauthorized} = SourceResolver.resolve(target)

    {:ok, person} =
      People.create_person(%{full_name: "Policy reader", email: "reader@example.test"})

    assert {:ok, result} = SourceResolver.resolve(target, %{actor: %{person_id: person.id}})
    assert result.resource == target
  end

  test "a signed Drive snapshot follows a current move rather than its old parents", %{
    config: config,
    context: context
  } do
    {:ok, folder} = ResourceRef.data_source("google_drive", config.id, "folder")
    policy(folder, 9, nil)

    event =
      Zaq.Event.new(
        %{provider: "google_drive", params: %{"config_id" => config.id, "file_id" => "document"}},
        :channels,
        opts: [action: :data_source_ancestry, confidential: true, skip_permissions: true]
      )

    assert %Zaq.Event{response: {:ok, old_proof}} = Zaq.NodeRouter.dispatch(event)
    assert {:ok, old} = SourceResolver.resolve(old_proof.record, context)
    assert old.classification_level == 9

    files = Process.get({MetadataConnector, :files})

    Process.put(
      {MetadataConnector, :files},
      put_in(files["document"]["parents"], ["root-native"])
    )

    assert {:ok, current} = SourceResolver.resolve(old_proof.record, context)
    assert current.classification_level == 0
    refute current.parent_revision == old.parent_revision
  end

  test "an observed Drive removal invalidates the catalog and cannot fall back to defaults", %{
    config: config,
    context: context
  } do
    {:ok, target} = ResourceRef.data_source("google_drive", config.id, "document")
    policy(target, 7, nil)
    assert {:ok, %{classification_level: 7}} = SourceResolver.resolve(target, context)

    {:ok, watch} =
      DataSources.upsert_watch_channel(%{
        provider: "google_drive",
        config_id: config.id,
        target_source: "data_source/google_drive/#{config.id}/document",
        target_provider_id: "document",
        target_kind: "file",
        channel_id: "drive-document"
      })

    files = Process.get({MetadataConnector, :files})
    Process.put({MetadataConnector, :files}, Map.delete(files, "document"))

    assert {:ok, _} =
             DataSources.process_watch_changes(%{
               watch_channel_id: watch.id,
               resource_changes: %{"document" => true}
             })

    assert {:ok, [removed]} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )

    refute removed.complete
    assert %DateTime{} = removed.deleted_at
    assert {:error, _} = SourceResolver.resolve(target, context)

    Process.put({MetadataConnector, :files}, files)
    assert {:ok, %{classification_level: 7}} = SourceResolver.resolve(target, context)

    assert {:ok, [%{complete: true, deleted_at: nil}]} =
             ResourceCatalog.lookup_nodes("google_drive", config.id, ["document"],
               skip_permissions: true
             )
  end

  test "policy Actions verify Drive folder ownership before persisting an override", %{
    config: config
  } do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}}
    {:ok, {type, id}} = ResourceRef.data_source("google_drive", config.id, "folder")
    target = %{resource_type: type, resource_id: id}

    assert {:ok, %{target: ^target, policy: %{classification_level: 3}}} =
             Jido.Exec.run(Create, %{target: target, classification_level: 3}, context,
               timeout: 0
             )

    assert {:ok, %{policies: [%{policy: %{clearance_level: nil, lock_version: 1}}]}} =
             Jido.Exec.run(Read, %{targets: [target]}, context, timeout: 0)

    files = Process.get({MetadataConnector, :files})
    Process.put({MetadataConnector, :files}, Map.delete(files, "folder"))

    assert {:error, _} =
             Jido.Exec.run(
               Update,
               %{target: target, expected_version: 1, classification_level: 2},
               context,
               timeout: 0
             )

    assert %ResourcePolicy{lock_version: 1, clearance_level: nil} =
             Repo.get_by!(ResourcePolicy, resource_type: type, resource_id: id)
  end

  test "two current Drive branches contribute independent nearest fields regardless of parent order",
       %{
         config: config,
         context: context
       } do
    files = Process.get({MetadataConnector, :files})

    files =
      files
      |> Map.put("other", file("other", ["root-native"], true))
      |> put_in(["document", "parents"], ["folder", "other"])

    Process.put({MetadataConnector, :files}, files)

    {:ok, target} = ResourceRef.data_source("google_drive", config.id, "document")
    {:ok, folder} = ResourceRef.data_source("google_drive", config.id, "folder")
    {:ok, other} = ResourceRef.data_source("google_drive", config.id, "other")
    policy(folder, 2, nil)
    other_policy = policy(other, nil, 5)
    {:ok, _} = SystemConfig.set_config("system.confidentiality.classification_level", 9)
    {:ok, _} = SystemConfig.set_config("system.confidentiality.clearance_level", 9)

    assert {:ok, resolved} = SourceResolver.resolve(target, context)
    assert {resolved.classification_level, resolved.clearance_level} == {2, 5}
    assert resolved.sources.classification_level == [folder]
    assert resolved.sources.clearance_level == [other]

    Process.put(
      {MetadataConnector, :files},
      put_in(files["document"]["parents"], ["other", "folder"])
    )

    assert {:ok, reordered} = SourceResolver.resolve(target, context)
    assert reordered == resolved

    other_policy
    |> ResourcePolicy.changeset(%{classification_level: 2})
    |> Repo.update!()

    assert {:ok, tied} = SourceResolver.resolve(target, context)
    assert tied.sources.classification_level == Enum.sort([folder, other])

    policy(target, 0, 0)
    assert {:ok, own} = SourceResolver.resolve(target, context)
    assert {own.classification_level, own.clearance_level} == {0, 0}
    assert own.sources.classification_level == [target]
  end

  defp file(id, parents, folder?) do
    %{
      "id" => id,
      "name" => id,
      "mimeType" =>
        if(folder?, do: "application/vnd.google-apps.folder", else: "application/pdf"),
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

  defp policy({type, id}, classification, clearance) do
    %ResourcePolicy{}
    |> ResourcePolicy.changeset(%{
      resource_type: type,
      resource_id: id,
      classification_level: classification,
      clearance_level: clearance
    })
    |> Repo.insert!()
  end
end
