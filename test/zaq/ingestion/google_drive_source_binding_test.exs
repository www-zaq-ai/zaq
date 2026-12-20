defmodule Zaq.Ingestion.GoogleDriveSourceBindingTest do
  use Zaq.DataCase, async: false

  alias Jido.Connect.Google.Drive.Normalizer
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Channels.{DataSourceBridge, JidoConnectBridge}
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.{ChannelConfig, Connect, DataSources}
  alias Zaq.Ingestion
  alias Zaq.Ingestion.{Chunk, ChunkRefresh, Document, IndexRequest, SourceBinding}
  alias Zaq.Permissions
  alias Zaq.ResourcePolicies.ResourceRef

  defmodule MetadataConnector do
    def actions(_integration) do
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
    end

    def invoke(_integration, "google.drive.file.get", params, _opts) do
      id = Map.get(params, :file_id) || Map.get(params, "file_id")
      send(self(), {:metadata_read, id})

      case Process.get({__MODULE__, :files}, %{})[id] do
        nil -> {:error, :not_found}
        raw -> with {:ok, file} <- Normalizer.file(raw), do: {:ok, %{file: file}}
      end
    end

    def invoke(_integration, "google.drive.permissions.list", params, _opts) do
      id = Map.get(params, :file_id) || Map.get(params, "file_id")
      send(self(), {:permission_read, id, params})

      case Process.get({__MODULE__, :permission_response}, :default) do
        :default ->
          permissions = Process.get({__MODULE__, :files}, %{})[id]["permissions"] || []

          with {:ok, mapped} <- normalize_permissions(permissions),
               do: {:ok, %{permissions: mapped}}

        response ->
          response
      end
    end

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
        name: "binding-drive-#{System.unique_integer([:positive])}",
        provider: "google_drive",
        kind: "data_source",
        enabled: true,
        settings: %{}
      })
      |> Repo.insert!()

    {:ok, credential} =
      Connect.create_credential(%{
        name: "binding-drive-credential-#{config.id}",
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

    {:ok, person} =
      People.create_person(%{full_name: "Source binding reader", email: "binding@example.test"})

    Process.put({MetadataConnector, :files}, %{
      "root" => file("root-native", [], "application/vnd.google-apps.folder"),
      "root-native" => file("root-native", [], "application/vnd.google-apps.folder"),
      "document" => file("document", ["root-native"])
    })

    :ok = Chunk.create_table(1536)
    Zaq.SystemConfigFixtures.seed_embedding_config()
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})

    %{
      config: config,
      actor: %{person_id: person.id},
      index_context: %{actor: %{user_id: user.id}}
    }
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
          "emailAddress" => "binding@example.test"
        }
      ]
    }
  end

  test "routed Drive owner proof binds its native scope as the encoded policy ref", ctx do
    event =
      Zaq.Event.new(
        %{
          provider: "google_drive",
          params: %{"config_id" => ctx.config.id, "file_id" => "document"}
        },
        :channels,
        actor: ctx.actor,
        opts: [action: :data_source_ancestry, confidential: true]
      )

    assert %Zaq.Event{response: {:ok, proof}} = Zaq.NodeRouter.dispatch(event)

    assert proof.resource == %{
             provider: "google_drive",
             config_id: to_string(ctx.config.id),
             provider_record_id: "document"
           }

    source = "data_source/google_drive/#{ctx.config.id}/document"

    {:ok, queued} =
      Provenance.seal(%{
        proof.record
        | name: "queued metadata",
          permissions: [],
          provenance_ref: nil
      })

    assert {:ok, document} = index(queued, "indexed", ctx)
    assert {:ok, _, fresh} = SourceBinding.refresh(source, %{actor: ctx.actor}, true)

    assert fresh.name == "document"
    assert fresh.permissions != []
    assert {:ok, _} = Provenance.verify_source(fresh)
    assert {:ok, binding} = SourceBinding.from_document(document.id)

    assert {:ok, expected_ref} =
             ResourceRef.data_source("google_drive", ctx.config.id, "document")

    assert binding.resource == expected_ref
    assert binding.provider == "google_drive"
    assert binding.config_id == to_string(ctx.config.id)
    assert binding.provider_record_id == "document"
    assert Document.get!(document.id).content == "indexed"
    assert_received {:metadata_read, "document"}

    {:ok, wrong_native} =
      Provenance.seal(%{
        proof.record
        | id: "other-native",
          attributes: Map.put(proof.record.attributes, "provider_record_id", "other-native"),
          provenance_ref: nil
      })

    assert {:error, :source_identity_changed} =
             IndexRequest.authorize_materialized(wrong_native, source, ctx.index_context)

    {:ok, wrong_config} =
      Provenance.seal(%{
        proof.record
        | attributes: Map.put(proof.record.attributes, "config_id", ctx.config.id + 1),
          provenance_ref: nil
      })

    assert {:error, :source_identity_changed} =
             IndexRequest.authorize_materialized(wrong_config, source, ctx.index_context)

    assert Document.get!(document.id).content == "indexed"
  end

  test "failed permission synchronization preserves grants independently of verified indexing",
       ctx do
    request = %{"config_id" => ctx.config.id, "file_id" => "document"}

    assert {:ok, %{record: signed}} =
             DataSourceBridge.source_ancestry("google_drive", request, %{actor: ctx.actor})

    source = "data_source/google_drive/#{ctx.config.id}/document"
    {:ok, unbound} = Document.insert_new(%{source: source, content: "retained"})

    assert {:ok, grant} =
             Permissions.grant(unbound, %{person_id: ctx.actor.person_id, access_rights: ["read"]})

    Process.put({MetadataConnector, :permission_response}, {:error, :not_found})

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, document} = index(signed, "Verified content", ctx)

      assert document.id == unbound.id
      assert document.content == "Verified content"
      assert {:ok, _binding} = SourceBinding.from_document(document)
      assert {:error, _reason} = Ingestion.sync_source_permissions(source)
      assert [%{id: retained_id}] = Permissions.list_direct(document)
      assert retained_id == grant.id
    end)
  end

  test "omitted metadata ACL still binds from the explicit permission operation", ctx do
    files = Process.get({MetadataConnector, :files})

    Process.put(
      {MetadataConnector, :files},
      Map.update!(files, "document", &Map.delete(&1, "permissions"))
    )

    {:ok, permission} =
      Normalizer.permission(%{
        "id" => "reader",
        "type" => "user",
        "role" => "reader",
        "emailAddress" => "binding@example.test"
      })

    Process.put(
      {MetadataConnector, :permission_response},
      {:ok, %{permissions: [Map.from_struct(permission)]}}
    )

    source = "data_source/google_drive/#{ctx.config.id}/document"

    assert {:ok, %{record: queued}} =
             DataSourceBridge.source_ancestry(
               "google_drive",
               %{"config_id" => ctx.config.id, "file_id" => "document"},
               %{actor: ctx.actor}
             )

    assert {:ok, document} = index(queued, "indexed", ctx)
    assert {:ok, _, fresh} = SourceBinding.refresh(source, %{actor: ctx.actor}, true)

    assert Enum.map(fresh.permissions, & &1.id) == ["reader"]
    assert {:ok, _binding} = SourceBinding.from_document(document.id)
    assert_received {:permission_read, "document", params}
    assert Map.get(params, :supports_all_drives) == true
  end

  test "trusted owner import receives a fresh loaded-empty permission list after revocation",
       ctx do
    source = "data_source/google_drive/#{ctx.config.id}/document"

    assert {:ok, %{record: queued}} =
             DataSourceBridge.source_ancestry(
               "google_drive",
               %{"config_id" => ctx.config.id, "file_id" => "document"},
               %{actor: ctx.actor}
             )

    Process.put({MetadataConnector, :permission_response}, {:ok, %{permissions: []}})

    assert {:ok, document} = index(queued, "updated", ctx)
    assert {:ok, _, fresh} = SourceBinding.refresh(source, %{skip_permissions: true}, true)

    assert fresh.permissions == []
    assert {:ok, _} = SourceBinding.from_document(document.id)
    assert Document.get!(document.id).content == "updated"
  end

  test "a Drive permission-only watch removes stale public access without reindexing", ctx do
    source = "data_source/google_drive/#{ctx.config.id}/document"
    files = Process.get({MetadataConnector, :files})
    public = %{"id" => "anyone", "type" => "anyone", "role" => "reader"}

    Process.put(
      {MetadataConnector, :files},
      put_in(files, ["document", "permissions"], [public])
    )

    assert {:ok, _, stale} = SourceBinding.refresh(source, %{skip_permissions: true}, true)
    assert [_] = stale.permissions
    assert {:ok, document} = index(stale, "Retained markdown", ctx)
    assert :ok = Ingestion.sync_source_permissions(source)
    assert Permissions.public?(document)
    assert {:ok, _} = Ingestion.mark_watch_active(%{source: source, kind: :file}, %{})

    assert {:ok, watch} =
             DataSources.upsert_watch_channel(%{
               provider: "google_drive",
               config_id: ctx.config.id,
               channel_id: "watch-#{Ecto.UUID.generate()}",
               target_source: source,
               target_provider_id: "document",
               target_kind: "file"
             })

    Process.put({MetadataConnector, :permission_response}, {:ok, %{permissions: []}})

    assert {:ok, %{root_job_id: nil, removed: 0}} =
             DataSources.process_watch_changes(%{
               watch_channel_id: watch.id,
               signals: [%{record: stale, change_type: :permissions_changed}]
             })

    refute Permissions.public?(document)
    assert Document.get!(document.id).content == "Retained markdown"
    assert {:ok, _} = SourceBinding.from_document(document.id)
  end

  defp index(record, content, ctx),
    do: ChunkRefresh.start(Ecto.UUID.generate(), record, content, ctx.index_context, nil)
end
