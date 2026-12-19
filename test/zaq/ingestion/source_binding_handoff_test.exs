defmodule Zaq.Ingestion.SourceBindingHandoffTest do
  use Zaq.DataCase, async: false

  alias Plug.Crypto.{KeyGenerator, MessageVerifier}
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Channels.Materializers.DataSourceDocument
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.{ChannelConfig, DataSources}
  alias Zaq.Event
  alias Zaq.Ingestion

  alias Zaq.Ingestion.{
    Api,
    Chunk,
    ChunkRefresh,
    Document,
    ExternalSource,
    IndexRequest,
    IngestJob
  }

  alias Zaq.Ingestion.SourceBinding
  alias Zaq.Materialization
  alias Zaq.Permissions
  alias Zaq.Storage
  alias Zaq.Storage.{StorageEntry, VolumeConfig}
  alias Zaq.TestSupport.{IndexingFixtures, OpenAIStub}

  setup do
    Zaq.SystemConfigFixtures.seed_embedding_config(%{model: "test-model", dimension: "1536"})
    :ok = Chunk.create_table(1536)

    Req.Test.stub(Zaq.Embedding.Client, fn conn ->
      Req.Test.json(conn, OpenAIStub.embedding_response(1536))
    end)

    folder = "handoff-#{Ecto.UUID.generate()}"
    root = Path.join(VolumeConfig.base_path(), folder)
    File.mkdir_p!(root)
    path = Path.join(root, "report.md")
    File.write!(path, "# Current report\n\nVerified content.")
    on_exit(fn -> File.rm_rf!(root) end)

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        provider: "disk",
        kind: "data_source",
        enabled: true,
        name: Ecto.UUID.generate(),
        settings: %{"volumes" => [%{"name" => "docs", "path" => folder}]}
      })
      |> Repo.insert!()

    {:ok, opts} = VolumeConfig.opts_for_channel_config(config)
    {:ok, entry} = Storage.file_info("docs", "report.md", opts)
    resource = %StorageEntry{id: entry.id}
    {:ok, _} = Permissions.grant_public(resource)

    {:ok, %{record: record}} =
      DataSourceBridge.source_ancestry("disk", %{"config_id" => config.id, "file_id" => entry.id})

    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})

    %{
      record: record,
      resource: resource,
      source: ExternalSource.source(record),
      path: path,
      config: config,
      actor: %{user_id: user.id}
    }
  end

  test "tracked ingestion and re-ingestion bind the same mounted identity and store no handle",
       ctx do
    Oban.Testing.with_testing_mode(:manual, fn ->
      job = enqueue(ctx.record, ctx.actor)
      queued = IndexRequest.read_input(job.root_job_id)
      refute Map.has_key?(queued["record"], "materialization_handle")
      assert {:ok, stored} = IndexRequest.record(queued)
      assert {:ok, %{"materialization_handle" => nil}} = Provenance.verify_source(stored)
      assert {:ok, initial, job} = IndexingFixtures.complete!(job)
      assert initial.content =~ "Current report"
      assert IndexRequest.read_input(job.root_job_id) == nil

      assert {:ok, binding} = SourceBinding.from_document(initial)
      assert binding.resource == {"storage_entry", ctx.resource.id}
      assert binding.config_id == to_string(ctx.config.id)

      File.write!(ctx.path, "# Current report\n\nUpdated source content.")

      assert {:ok, updated, _job} =
               ctx.record |> enqueue(ctx.actor) |> IndexingFixtures.complete!()

      assert updated.id == initial.id
      assert updated.content =~ "Updated source content"
      assert {:ok, ^binding} = SourceBinding.from_document(updated)
    end)
  end

  test "direct Disk reads do not broadcast Storage child events", ctx do
    Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")

    assert {:ok, %{record: %{content: bytes}}} =
             Materialization.materialize_record(ctx.record, %{}, "Disk read failed", %{})

    assert bytes =~ "Current report"
    refute_received {:node_router_event, %Event{next_hop: %Zaq.EventHop{destination: :storage}}}
  end

  test "direct v1 data-source handles honor private grants and keep reads confidential", ctx do
    {:ok, person} = People.create_person(%{full_name: "Private Disk handle reader"})
    assert :ok = Permissions.revoke_public(ctx.resource)
    {:ok, _} = Permissions.grant(ctx.resource, %{person_id: person.id, access_rights: ["read"]})

    {:ok, handle} =
      DataSourceDocument.issue("disk", ctx.resource.id, %{"config_id" => ctx.config.id})

    Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")

    assert {:ok, %{record: %{content: bytes}}} =
             Materialization.materialize(handle, %{actor: %{person_id: person.id}})

    assert bytes =~ "Current report"
    refute Permissions.public?(ctx.resource)
    refute_received {:node_router_event, %Event{next_hop: %Zaq.EventHop{destination: :storage}}}
  end

  test "an Engine-validated folder watch indexes its private child and syncs current grants",
       ctx do
    folder = %StorageEntry{id: ctx.record.parent_id}
    {:ok, reader} = People.create_person(%{full_name: "Folder watch reader"})
    {:ok, _} = Permissions.grant_public(folder)

    {:ok, %{record: parent}} =
      DataSourceBridge.source_ancestry("disk", %{
        "config_id" => ctx.config.id,
        "file_id" => folder.id
      })

    assert parent.kind == :folder
    assert :ok = Permissions.revoke_public(folder)
    assert :ok = Permissions.revoke_public(ctx.resource)
    {:ok, _} = Permissions.grant(ctx.resource, %{person_id: reader.id, access_rights: ["read"]})
    source = ExternalSource.source(parent)

    {:ok, _} =
      Document.insert_new(%{
        source: source,
        watch_status: "watched",
        metadata: %{"entry_type" => "folder"}
      })

    {:ok, watch} =
      DataSources.upsert_watch_channel(%{
        provider: "disk",
        config_id: ctx.config.id,
        channel_id: "watch-#{Ecto.UUID.generate()}",
        target_source: source,
        target_provider_id: parent.id,
        target_kind: "folder",
        status: "active"
      })

    Phoenix.PubSub.subscribe(Zaq.PubSub, "node_router:events")

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, %{root_job_id: id}} =
               DataSources.process_watch_changes(%{watch_channel_id: watch.id, records: [parent]})

      assert is_integer(id)
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :ingestion)
      job = Repo.get_by!(IngestJob, file_path: ctx.source)
      assert {:ok, document, _job} = IndexingFixtures.complete!(job)

      assert {:ok, %{resource: {"storage_entry", entry_id}}} =
               SourceBinding.from_document(document)

      assert entry_id == ctx.resource.id
      assert :ok = Ingestion.sync_source_permissions(ctx.source)
      assert Permissions.can?(reader, :read, document)
      refute Permissions.public?(document)
    end)

    refute_received {:node_router_event, %Event{next_hop: %Zaq.EventHop{destination: :storage}}}
  end

  test "fresh permission synchronization ignores the job's stale public snapshot", ctx do
    {:ok, reader} = People.create_person(%{full_name: "Retained Disk reader"})
    {:ok, _} = Permissions.grant(ctx.resource, %{person_id: reader.id, access_rights: ["read"]})

    Oban.Testing.with_testing_mode(:manual, fn ->
      job = enqueue(ctx.record, ctx.actor)
      assert :ok = Permissions.revoke_public(ctx.resource)
      assert {:ok, document, _job} = IndexingFixtures.complete!(job)
      assert :ok = Ingestion.sync_source_permissions(ctx.source)
      refute Permissions.public?(document)
      assert Permissions.can?(reader, :read, document)
    end)
  end

  test "revoked owner reads and invalid provenance cannot stage content", ctx do
    assert :ok = Permissions.revoke_public(ctx.resource)
    invalid = %{ctx.record | provenance_ref: ctx.record.provenance_ref <> "tampered"}

    assert {:error, :invalid_record_provenance} =
             Materialization.materialize_record(invalid, %{}, "Disk read failed", %{})

    assert {:error, _reason} = SourceBinding.refresh(ctx.source, %{})
    refute Document.get_by_source(ctx.source)
  end

  test "an unsigned write or different source route cannot overwrite bound content", ctx do
    assert {:ok, document} =
             ChunkRefresh.start(
               Ecto.UUID.generate(),
               ctx.record,
               "Verified content",
               %{actor: ctx.actor},
               nil
             )

    unsigned = %{ctx.record | provenance_ref: nil}

    assert {:error, :invalid_source_record} =
             ChunkRefresh.start(
               Ecto.UUID.generate(),
               unsigned,
               "Foreign content",
               %{actor: ctx.actor},
               nil
             )

    other_source = "data_source/disk/#{ctx.config.id}/#{Ecto.UUID.generate()}"
    materialized = %{ctx.record | content: "Foreign content"}

    assert {:error, :source_identity_changed} =
             IndexRequest.authorize_materialized(materialized, other_source, %{actor: ctx.actor})

    assert Repo.reload!(document).content == "Verified content"
    assert {:ok, %{resource: {"storage_entry", entry_id}}} = SourceBinding.from_document(document)
    assert entry_id == ctx.resource.id
    refute Document.get_by_source(other_source)
  end

  test "legacy signed owner scope wins over unsigned attributes and missing scope is denied",
       ctx do
    owner = legacy_record(ctx.record, [])
    changed = %{owner | attributes: Map.put(owner.attributes, "provider", "sharepoint")}
    assert {:ok, source} = IndexRequest.validate_record(changed)
    assert source == ctx.source

    unscoped = legacy_record(ctx.record, ["provider", "config_id"])
    assert {:error, :invalid_source_record} = IndexRequest.validate_record(unscoped)
    refute Document.get_by_source(ctx.source)
  end

  test "actor and request skip flags cannot grant watch-service authority", ctx do
    assert :ok = Permissions.revoke_public(ctx.resource)
    {:ok, document} = Document.insert_new(%{source: ctx.source, watch_status: "watched"})

    event =
      Event.new(
        %{
          provider: "disk",
          config_id: ctx.config.id,
          records: [ctx.record],
          skip_permissions: true
        },
        :ingestion,
        actor: %{skip_permissions: true},
        opts: [action: :process_data_source_changes]
      )

    assert %Event{response: {:error, :unauthorized}} =
             Api.handle_event(event, :process_data_source_changes, nil)

    assert {:error, :unresolved_source} = SourceBinding.from_document(document)
    refute Repo.exists?(IngestJob)
  end

  test "a validated watch cannot lend its owner access to unsigned or foreign records", ctx do
    {:ok, document} = Document.insert_new(%{source: ctx.source, watch_status: "watched"})

    {:ok, watch} =
      DataSources.upsert_watch_channel(%{
        provider: "disk",
        config_id: ctx.config.id,
        channel_id: "watch-#{Ecto.UUID.generate()}",
        target_source: ctx.source,
        target_provider_id: ctx.resource.id,
        target_kind: "file",
        status: "active"
      })

    {:ok, foreign} =
      Provenance.seal(%{
        ctx.record
        | attributes: Map.put(ctx.record.attributes, "config_id", ctx.config.id + 1)
      })

    for record <- [foreign, %{ctx.record | provenance_ref: nil}] do
      assert {:error, :invalid_watch_source} =
               DataSources.process_watch_changes(%{watch_channel_id: watch.id, records: [record]})

      refute Repo.exists?(IngestJob)
      assert {:error, :unresolved_source} = SourceBinding.from_document(document)
    end
  end

  defp legacy_record(record, removed_claims) do
    {:ok, claims} = Provenance.verify(record)
    key = KeyGenerator.generate(ZaqWeb.Endpoint.config(:secret_key_base), "zaq.record.provenance")

    payload =
      Jason.encode!(%{"v" => 1, "claims" => Map.drop(claims, ["source" | removed_claims])})

    %{record | provenance_ref: MessageVerifier.sign(payload, key)}
  end

  defp enqueue(%Record{} = record, actor) do
    id = Ecto.UUID.generate()

    assert {:ok, %{root_job_id: root}} =
             IndexRequest.enqueue(%{attempt_id: id, record: record}, %{actor: actor})

    assert %IngestJob{root_job_id: ^root} = job = Repo.get!(IngestJob, id)
    job
  end
end
