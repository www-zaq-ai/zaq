defmodule Zaq.Ingestion.SourceBindingTest do
  use Zaq.DataCase, async: false
  use ExUnitProperties

  alias Zaq.AccountsFixtures
  alias Zaq.Channels.DataSourceBridge
  alias Zaq.Contracts.Record
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Ingestion.{Chunk, ChunkRefresh, Document, ExternalSource, IndexRequest, SourceBinding}
  alias Zaq.Permissions
  alias Zaq.Permissions.DocumentPermission
  alias Zaq.ResourcePolicies.ResourceRef
  alias Zaq.Storage
  alias Zaq.Storage.{StorageEntry, VolumeConfig}

  setup do
    Zaq.SystemConfigFixtures.seed_embedding_config()
    :ok = Chunk.create_table(1536)
    folder = "binding-#{Ecto.UUID.generate()}"
    root = Path.join(VolumeConfig.base_path(), folder)

    for path <- [root, root <> "-other"] do
      File.mkdir_p!(path)
      File.write!(Path.join(path, "report.md"), "original")
      on_exit(fn -> File.rm_rf!(path) end)
    end

    [first, second, wrong_root] =
      for path <- [folder, folder, folder <> "-other"] do
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          provider: "disk",
          kind: "data_source",
          enabled: true,
          name: Ecto.UUID.generate(),
          settings: %{"volumes" => [%{"name" => "docs", "path" => path}]}
        })
        |> Repo.insert!()
      end

    {:ok, opts} = VolumeConfig.opts_for_channel_config(first)
    {:ok, file} = Storage.file_info("docs", "report.md", opts)
    entry = %StorageEntry{id: file.id}
    {:ok, _grant} = Permissions.grant_public(entry)

    {:ok, %{record: record}} =
      DataSourceBridge.source_ancestry("disk", %{"config_id" => first.id, "file_id" => file.id})

    admin = AccountsFixtures.super_admin_fixture(%{must_change_password: false})

    %{
      first: first,
      second: second,
      wrong_root: wrong_root,
      record: record,
      entry: entry,
      source: ExternalSource.source(record),
      context: %{actor: %{user_id: admin.id}}
    }
  end

  test "reads only persisted canonical binding and ordinary inserts preserve bound content",
       ctx do
    {:ok, unbound} = Document.insert_new(%{source: ctx.source, metadata: %{"provider" => "disk"}})

    assert {:error, :unresolved_source} =
             SourceBinding.from_document(%{
               unbound
               | source_policy_type: "storage_entry",
                 source_policy_id: ctx.entry.id
             })

    assert {:error, :not_found} = SourceBinding.from_document(9_000_000_000)
    assert {:error, :unresolved_source} = SourceBinding.from_documents([unbound.id])
    assert {:error, :not_found} = SourceBinding.from_documents([unbound.id, 9_000_000_000])

    assert {:ok, saved} = index(ctx.record, "verified", ctx)
    assert saved.id == unbound.id
    assert {:ok, binding} = SourceBinding.from_document(%{unbound | source_policy_id: "forged"})
    assert binding.resource == {"storage_entry", ctx.entry.id}
    assert binding.config_id == to_string(ctx.first.id)
    id = unbound.id
    assert {:ok, %{^id => ^binding}} = SourceBinding.from_documents([id, id])

    assert {:ok, %{id: ^id, content: "verified"}} =
             Document.insert_new(%{
               source: ctx.source,
               content: "ordinary",
               title: "forged title",
               metadata: %{"provider" => "forged"},
               source_policy_id: "forged"
             })

    assert Document.get!(id) == saved
    assert {:ok, ^binding} = SourceBinding.from_document(id)
  end

  test "invalid inputs and a conflicting persisted identity cannot replace content", ctx do
    assert {:error, :invalid_source_record} = index(nil, "replacement", ctx)
    assert {:error, :invalid_markdown} = index(ctx.record, %{rejected: true}, ctx)
    assert {:ok, saved} = index(ctx.record, "retained", ctx)
    other = Ecto.UUID.generate()

    saved
    |> Ecto.Changeset.change(source_policy_id: other, source_native_id: other)
    |> Repo.update!()

    assert {:error, :source_identity_changed} = index(ctx.record, "replacement", ctx)
    assert Document.get!(saved.id).content == "retained"
    assert Document.get!(saved.id).source_policy_id == other
  end

  test "unbound sources keep using the normal fenced writer", ctx do
    {:ok, record} =
      Provenance.seal(%Record{
        id: "unbound",
        kind: :file,
        attributes: %{"provider" => "fixture", "config_id" => "fixtures"}
      })

    assert {:ok, first} = index(record, "first", ctx)
    assert {:ok, updated} = index(record, "second", ctx)
    assert updated.id == first.id
    assert updated.content == "second"
    assert {:error, :unresolved_source} = SourceBinding.from_document(updated)
  end

  test "an inconsistent persisted route cannot be adopted or used for grant projection", ctx do
    {:ok, document} = Document.insert_new(%{source: ctx.source, content: "retained"})

    invalid =
      document
      |> Ecto.Changeset.change(
        source_policy_type: "storage_entry",
        source_policy_id: ctx.entry.id,
        source_kind: "file",
        source_provider: "disk",
        source_config_id: to_string(ctx.first.id),
        source_native_id: Ecto.UUID.generate()
      )
      |> Repo.update!()

    assert {:error, :unresolved_source} = SourceBinding.from_document(invalid.id)
    assert {:error, :unresolved_source} = SourceBinding.check_route(invalid)
    assert {:error, :unresolved_source} = index(ctx.record, "rejected", ctx)
    assert Document.get!(invalid.id).content == "retained"
  end

  test "serialized and native Records address the same source", ctx do
    assert {:ok, first} = index(ctx.record, "native", ctx)
    assert {:ok, restored} = ctx.record |> Jason.encode!() |> Jason.decode!() |> Record.from_map()
    assert {:ok, second} = index(restored, "serialized", ctx)
    assert second.id == first.id
    assert second.content == "serialized"
    assert second.source == ctx.source
  end

  test "batched reload limits distinct requested documents" do
    assert {:ok, %{}} = SourceBinding.from_documents([])
    assert {:error, :source_batch_too_large} = SourceBinding.from_documents(Enum.to_list(1..1001))
  end

  test "a signed but wrong-root route cannot establish a binding", ctx do
    {:ok, record} =
      Provenance.seal(%{
        ctx.record
        | attributes: Map.put(ctx.record.attributes, "config_id", ctx.wrong_root.id)
      })

    assert {:error, :not_found} = index(record, "wrong mount", ctx)
    refute Document.get_by_source(ExternalSource.source(record))
  end

  test "retries preserve identity and grants; another route and revoked access cannot replace content",
       ctx do
    assert {:ok, saved} = index(ctx.record, "first", ctx)
    {:ok, grant} = Permissions.grant_public(saved)
    assert {:ok, retry} = index(ctx.record, "second", ctx)
    assert retry.id == saved.id
    assert retry.content == "second"

    {:ok, %{record: other}} =
      DataSourceBridge.source_ancestry("disk", %{
        "config_id" => ctx.second.id,
        "file_id" => ctx.entry.id
      })

    assert {:ok, _} = Provenance.verify_source(other)

    assert {:error, :source_identity_changed} =
             IndexRequest.authorize_materialized(other, ctx.source, ctx.context)

    assert Repo.get!(DocumentPermission, grant.id).resource_id == to_string(saved.id)

    assert :ok = Permissions.revoke_public(ctx.entry)
    staff = AccountsFixtures.staff_fixture(%{must_change_password: false})
    ordinary = %{actor: %{user_id: staff.id}, back_office: true}

    assert {:error, :unauthorized} =
             ChunkRefresh.start(Ecto.UUID.generate(), ctx.record, "denied", ordinary, nil)

    assert Document.get!(saved.id).content == "second"
  end

  test "current owner can certify an empty ACL independently of the queued public grant", ctx do
    assert is_list(ctx.record.permissions) and ctx.record.permissions != []
    {:ok, unbound} = Document.insert_new(%{source: ctx.source, content: "previous"})
    assert :ok = Permissions.revoke_public(ctx.entry)
    assert {:ok, saved} = index(ctx.record, "latest", ctx)
    assert saved.id == unbound.id
    assert saved.content == "latest"

    assert {:ok, binding, fresh} =
             SourceBinding.refresh(ctx.source, %{skip_permissions: true}, true)

    assert fresh.permissions == []
    assert {:ok, %{"provider_record_id" => id}} = Provenance.verify_source(fresh)
    assert id == ctx.entry.id
    assert {:ok, ^binding} = SourceBinding.from_document(saved.id)
  end

  test "signed external native coordinates preserve exact bytes without granting owner availability" do
    native_id = "folder/漢字: whitespace "
    {:ok, sealed} = external_record(native_id, 12)
    assert {:ok, binding} = SourceBinding.from_record(sealed)
    assert binding.provider_record_id == native_id
    assert {:ok, expected} = ResourceRef.data_source("google_drive", "12", native_id)
    assert binding.resource == expected

    assert {:error, :invalid_source_provenance} =
             SourceBinding.from_record(%{sealed | kind: :folder})
  end

  property "a signed locator retains the exact external scope and native ID" do
    check all(
            config_id <- integer(1..10_000),
            suffix <- string(:alphanumeric, min_length: 1, max_length: 32),
            max_runs: 30
          ) do
      native_id = "root/" <> suffix
      assert {:ok, record} = external_record(native_id, config_id)
      assert {:ok, binding} = SourceBinding.from_record(record)
      expected_config = Integer.to_string(config_id)
      assert binding.config_id == expected_config

      assert {:ok,
              %{
                provider: "google_drive",
                config_id: ^expected_config,
                provider_record_id: ^native_id
              }} =
               ResourceRef.decode_data_source(binding.resource)
    end
  end

  defp index(record, markdown, ctx),
    do: ChunkRefresh.start(Ecto.UUID.generate(), record, markdown, ctx.context, nil)

  defp external_record(id, config_id) do
    Provenance.seal(%Record{
      id: id,
      kind: :file,
      parent_ids: ["parent"],
      attributes: %{
        "provider" => "google_drive",
        "config_id" => config_id,
        "provider_record_id" => id,
        "parent_revision" => "revision"
      }
    })
  end
end
