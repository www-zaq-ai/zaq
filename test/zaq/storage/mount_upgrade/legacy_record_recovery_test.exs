defmodule Zaq.Storage.MountUpgrade.LegacyRecordRecoveryTest do
  use Zaq.DataCase, async: false

  alias Plug.Crypto.{KeyGenerator, MessageVerifier}
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Ingestion
  alias Zaq.Ingestion.{Document, IndexRequest, IngestJob, IngestWorker, SourceBinding}
  alias Zaq.Materialization
  alias Zaq.Permissions
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, StorageEntry, VolumeConfig}
  alias Zaq.Storage.Materializers.DiskDocument
  alias Zaq.Storage.MountUpgrade.Executor

  setup do
    base = VolumeConfig.base_path()
    folder = "cutover-recovery-#{Ecto.UUID.generate()}"
    root = Path.join(base, folder)
    for dir <- ["one", "two"], do: File.mkdir_p!(Path.join(root, dir))
    File.write!(Path.join(root, "one/report.md"), "# Retained private recovery bytes\n")
    on_exit(fn -> File.rm_rf!(root) end)
    volume = "recovery-#{Ecto.UUID.generate()}"

    configs =
      for dir <- ["one", "two"] do
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          provider: "disk",
          kind: "data_source",
          name: Ecto.UUID.generate(),
          settings: %{"volumes" => [%{"name" => volume, "path" => "#{folder}/#{dir}"}]}
        })
        |> Repo.insert!()
      end

    config = hd(configs)
    {:ok, old} = EntryCatalog.ensure(volume, "report.md", :file)
    {:ok, reader} = People.create_person(%{full_name: "Deliberately reauthorized reader"})
    path = "#{volume}/report.md"
    context = %{actor: %{person_id: reader.id}}

    docs =
      for id <- [path, old.id] do
        {:ok, doc} =
          Document.insert_new(%{
            source: "data_source/disk/#{config.id}/#{id}",
            content: "retained indexed content"
          })

        {:ok, _} = Permissions.grant_public(doc)
        doc
      end

    opts = [
      skip_permissions: true,
      offline: true,
      writers_stopped: true,
      backup_confirmed: true,
      deliver: false,
      storage_config: [base_path: base]
    ]

    %{
      config: config,
      other_config: List.last(configs),
      old: old,
      reader: reader,
      path: path,
      context: context,
      docs: docs,
      opts: opts
    }
  end

  test "queued legacy paths fail closed after private fresh recovery while direct legacy alias reads remain compatible",
       context do
    record = legacy_record(context.path, context.config.id)
    job = queue(record)
    cutover(context.opts)
    {:ok, runtime} = VolumeConfig.opts_for_channel_config(context.config)

    {:ok, fresh} =
      Storage.describe_document(context.path, Keyword.put(runtime, :skip_permissions, true))

    refute fresh.id == context.old.id
    {:ok, _} = Permissions.grant(%StorageEntry{id: fresh.id}, %{person_id: context.reader.id})
    refute Permissions.public?(%StorageEntry{id: fresh.id})

    assert {:ok, %{record: %Record{content: bytes}}} =
             Materialization.materialize(record.materialization_handle, context.context)

    assert bytes == "# Retained private recovery bytes\n"
    assert {:cancel, :source_identity_changed} = perform(job, 1)
    assert Repo.get!(IngestJob, job.id).status == "failed"
    for doc <- context.docs, do: refute(Permissions.public?(doc))
    assert EntryCatalog.by_id(context.old.id).mount_id == nil

    assert {:error, :not_found} =
             Storage.describe_document(
               context.old.id,
               Keyword.put(runtime, :skip_permissions, true)
             )
  end

  test "stable legacy UUID jobs refresh current owner permissions instead of importing the stale public snapshot",
       context do
    Repo.delete!(context.other_config)

    {:ok, _} =
      Permissions.grant(%StorageEntry{id: context.old.id}, %{person_id: context.reader.id})

    record = legacy_record(context.old.id, context.config.id)
    cutover(context.opts)
    doc = List.last(context.docs)
    assert {:ok, _, fresh} = SourceBinding.refresh(doc.source, context.context, true)
    assert fresh.id == record.id
    assert {:ok, claims} = Provenance.verify(fresh)
    assert claims["source"]["provider_record_id"] == context.old.id
    assert claims["source"]["config_id"] == to_string(context.config.id)
    assert :ok = Ingestion.sync_source_permissions(doc.source, context.context)
    refute Permissions.public?(doc)
    assert Permissions.can?(context.reader, :read, doc)
  end

  test "old UUID jobs and delayed UUID/path permission projections cannot restore cleaned grants",
       context do
    job = queue(legacy_record(context.old.id, context.config.id))
    cutover(context.opts)
    assert {:cancel, _reason} = perform(job)

    for id <- [context.old.id, context.path] do
      assert {:error, {:document_sync_failed, ^id, _reason}} =
               Ingestion.sync_data_source_permission_projection(
                 "disk",
                 to_string(context.config.id),
                 [id],
                 context.context
               )
    end

    for doc <- context.docs, do: refute(Permissions.public?(doc))
  end

  defp cutover(opts) do
    {:ok, preview} = Executor.preview(opts)
    {:ok, _} = Executor.execute(preview.fingerprint, opts)
  end

  defp perform(job, attempt \\ 3),
    do: IngestWorker.perform(%{Repo.get!(Oban.Job, job.root_job_id) | attempt: attempt})

  defp queue(record) do
    admin = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    id = Ecto.UUID.generate()

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, %{root_job_id: root}} =
               IndexRequest.enqueue(%{attempt_id: id, record: record}, %{
                 actor: %{user_id: admin.id}
               })

      assert %IngestJob{root_job_id: ^root} = job = Repo.get!(IngestJob, id)
      job
    end)
  end

  defp legacy_record(id, config_id) do
    {:ok, handle} = DiskDocument.issue(id, %{"config_id" => config_id})

    {:ok, record} =
      Provenance.seal(%Record{
        id: id,
        kind: :file,
        name: "report.md",
        mime_type: "text/markdown",
        materialization_handle: handle,
        permissions: [
          %Record{
            id: "public",
            kind: :permission,
            attributes: %{"type" => "public", "access_rights" => ["read"]}
          }
        ],
        attributes: %{
          "provider" => "disk",
          "config_id" => to_string(config_id),
          "provider_record_id" => id
        }
      })

    {:ok, claims} = Provenance.verify(record)
    key = KeyGenerator.generate(ZaqWeb.Endpoint.config(:secret_key_base), "zaq.record.provenance")
    payload = Jason.encode!(%{"v" => 1, "claims" => Map.delete(claims, "source")})
    %{record | provenance_ref: MessageVerifier.sign(payload, key)}
  end
end
