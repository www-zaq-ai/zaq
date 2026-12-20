defmodule Zaq.ResourcePolicies.SourceResolverTest do
  use Zaq.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias Plug.Crypto.{KeyGenerator, MessageVerifier}
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Contracts.Record.Provenance
  alias Zaq.Engine.Actions.ResourcePolicies.{Contract, Create, Read, Update}
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Resources.Query
  alias Zaq.Ingestion.{Document, SourceBinding}
  alias Zaq.Permissions
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.ResourcePolicies
  alias Zaq.ResourcePolicies.SourceResolver
  alias Zaq.ResourcePolicies.VisibilityGrant
  alias Zaq.Storage
  alias Zaq.Storage.StorageEntry
  alias Zaq.Storage.VolumeConfig
  alias Zaq.System, as: SystemConfig

  setup do
    folder = "policy-source-#{Ecto.UUID.generate()}"
    root = Path.join(VolumeConfig.base_path(), folder)
    File.mkdir_p!(Path.join(root, "one/folder"))
    File.mkdir_p!(Path.join(root, "one/destination"))
    File.mkdir_p!(Path.join(root, "two/folder"))
    File.write!(Path.join(root, "one/folder/file.txt"), "one")
    File.write!(Path.join(root, "two/folder/file.txt"), "two")
    on_exit(fn -> File.rm_rf!(root) end)

    configs =
      for side <- ["one", "two"] do
        %ChannelConfig{}
        |> ChannelConfig.changeset(%{
          provider: "disk",
          kind: "data_source",
          name: Ecto.UUID.generate(),
          settings: %{"volumes" => [%{"name" => "docs", "path" => "#{folder}/#{side}"}]}
        })
        |> Repo.insert!()
      end

    [first, second] = configs
    {:ok, opts} = VolumeConfig.opts_for_channel_config(first)
    {:ok, other_opts} = VolumeConfig.opts_for_channel_config(second)

    {:ok, file} =
      Storage.file_info("docs", "folder/file.txt", Keyword.put(opts, :skip_permissions, true))

    {:ok, other} =
      Storage.file_info(
        "docs",
        "folder/file.txt",
        Keyword.put(other_opts, :skip_permissions, true)
      )

    %{
      first: first,
      second: second,
      source_file: file,
      other: other,
      opts: opts,
      context: %{skip_permissions: true}
    }
  end

  test "unindexed file inherits nearest folder per field, and own zero wins", %{
    first: config,
    source_file: file,
    context: context
  } do
    binding = binding(config, file.id)
    parent = {"storage_entry", file.parent_id}
    policy(parent, 8, nil)
    defaults(3, 6)

    assert {:ok, result} = SourceResolver.resolve(binding, context)
    assert result.resource == binding.resource
    assert result.classification_level == 8
    assert result.clearance_level == 6
    assert result.sources.classification_level == [parent]
    assert result.sources.clearance_level == [binding.resource]
    assert is_binary(result.parent_revision)

    policy(binding.resource, 0, 1)
    assert {:ok, own} = SourceResolver.resolve(binding, context)
    assert own.classification_level == 0
    assert own.clearance_level == 1
    assert own.sources.classification_level == [binding.resource]
  end

  test "visibility targets derive file and folder scope from the current Disk owner", %{
    first: first,
    second: second,
    source_file: source
  } do
    target = %{resource_type: "storage_entry", resource_id: source.id, disk_config_id: first.id}
    file_id = source.id
    folder_id = source.parent_id

    assert {:ok, {{"storage_entry", ^file_id}, "source_file"}} =
             ResourcePolicies.verify_visibility_target(Map.put(target, :kind, :folder))

    assert {:ok, {{"storage_entry", ^folder_id}, "source_folder"}} =
             ResourcePolicies.verify_visibility_target(%{target | resource_id: folder_id})

    assert {:error, _} =
             ResourcePolicies.verify_visibility_target(%{target | disk_config_id: second.id})
  end

  test "policy queries count only the verified Disk target across an indexed alias and omit tombstones",
       %{first: first, source_file: source, other: other, opts: opts} do
    binding = binding(first, source.id)
    {type, source_id} = binding.resource
    policy(binding.resource, 6, 9)
    policy({"storage_entry", other.id}, 7, nil)
    {:ok, viewer} = People.create_person(%{full_name: "Disk policy viewer"})

    %VisibilityGrant{}
    |> VisibilityGrant.changeset(%{
      scope: :resource,
      resource_type: type,
      resource_id: source_id,
      person_id: viewer.id
    })
    |> Repo.insert!()

    params = %{mode: "query", resource_type: "resource_policy"}
    context = %{actor: %{person: %{id: viewer.id}}}
    expected = %{resource_type: type, resource_id: source_id, classification_level: 6}
    assert {:ok, %{total_count: 1, resources: [^expected]}} = Query.execute(params, context)

    {:ok, document} = Document.insert_new(%{source: "data_source/disk/#{first.id}/#{source.id}"})
    {:ok, changeset} = document |> Document.changeset(%{}) |> SourceBinding.put_changes(binding)
    Repo.update!(changeset)

    alias_params =
      Map.put(params, :filters, %{
        "resource_type" => "document",
        "resource_id" => to_string(document.id)
      })

    assert {:ok, %{total_count: 1, resources: [^expected]}} = Query.execute(alias_params, context)

    assert {:ok, _} =
             Storage.delete_document(
               %{"file_id" => source.id},
               Keyword.put(opts, :skip_permissions, true)
             )

    assert {:ok, %{total_count: 0, resources: []}} = Query.execute(params, context)
    assert {:ok, %{total_count: 0, resources: []}} = Query.execute(alias_params, context)
  end

  test "unindexed folder and root resolve from signed owner records", %{
    first: config,
    source_file: file,
    context: context
  } do
    assert {:ok, folder} = routed_proof(config, file.parent_id, context)
    assert {:ok, result} = SourceResolver.resolve(folder.record, context)
    assert result.resource == {"storage_entry", file.parent_id}

    root_id = folder.ancestors |> List.last() |> elem(1)
    assert {:ok, root} = routed_proof(config, root_id, context)
    assert root.ancestors == []
    assert {:ok, resolved_root} = SourceResolver.resolve(root.record, context)
    assert resolved_root.resource == {"storage_entry", root_id}
    assert resolved_root.classification_level == 0
  end

  test "exact configuration route is mandatory even when another configuration has the same path",
       %{
         first: first,
         second: second,
         source_file: file,
         other: other,
         context: context
       } do
    assert file.id != other.id

    assert {:error, :source_route_required} =
             SourceResolver.resolve({"storage_entry", file.id}, context)

    assert {:error, :not_found} = SourceResolver.resolve(binding(second, file.id), context)
    assert {:ok, _} = SourceResolver.resolve(binding(first, file.id), context)

    first |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()

    assert {:error, {:channel_disabled, "disk"}} =
             SourceResolver.resolve(binding(first, file.id), context)

    assert {:ok, _} = SourceResolver.resolve(binding(second, other.id), context)
  end

  test "signed stale record is only a locator; current owner determines revision and policy", %{
    first: config,
    source_file: file,
    opts: opts,
    context: context
  } do
    assert {:ok, proof} = routed_proof(config, file.id, context)
    assert {:ok, _} = Provenance.verify_source(proof.record)
    old_revision = proof.parent_revision

    {:ok, _} =
      Storage.file_info("docs", "destination", Keyword.put(opts, :skip_permissions, true))

    assert :ok =
             Storage.rename_entry(
               "docs",
               "folder",
               "destination/folder",
               Keyword.put(opts, :skip_permissions, true)
             )

    assert {:ok, result} = SourceResolver.resolve(proof.record, context)
    refute result.parent_revision == old_revision
    assert result.resource == {"storage_entry", file.id}

    assert {:error, :invalid_record_provenance} =
             SourceResolver.resolve(%{proof.record | provenance_ref: "forged"}, context)
  end

  test "batch duplicates share a result and any wrong route aborts the whole batch", %{
    first: first,
    second: second,
    source_file: file,
    context: context
  } do
    valid = binding(first, file.id)
    resource = valid.resource
    assert {:ok, %{^resource => result}} = SourceResolver.resolve_many([valid, valid], context)
    assert result.resource == valid.resource

    assert {:error, :not_found} =
             SourceResolver.resolve_many([valid, binding(second, file.id)], context)

    assert {:ok, %{}} = SourceResolver.resolve_many([])

    assert {:error, :source_batch_too_large} =
             SourceResolver.resolve_many(
               for(
                 _ <- 1..1001,
                 id = Ecto.UUID.generate(),
                 do: %{
                   valid
                   | provider_record_id: id,
                     resource: {"storage_entry", id}
                 }
               ),
               context
             )
  end

  test "malformed input and context fail with typed errors before owner reads", %{
    first: config,
    source_file: file
  } do
    assert {:error, :invalid_resource} =
             SourceResolver.resolve_many([binding(config, file.id)], nil)

    assert {:error, :unresolved_source} =
             SourceResolver.resolve({"document", String.duplicate("9", 1_000_000)})

    forged = %{binding(config, file.id) | config_id: "01"}
    assert {:error, :invalid_source_identity} = SourceResolver.resolve(forged)
  end

  test "document references reload the persisted six-field binding, not caller fields", %{
    first: config,
    source_file: file,
    context: context
  } do
    source = "data_source/disk/#{config.id}/#{file.id}"
    {:ok, document} = Document.insert_new(%{source: source, metadata: %{"provider" => "disk"}})
    forged = %{document | source_policy_type: "storage_entry", source_policy_id: file.id}
    assert {:error, :unresolved_source} = SourceResolver.resolve(forged, context)

    assert {:ok, proof} = routed_proof(config, file.id, context)
    {:ok, _} = Permissions.grant_public(%StorageEntry{id: file.id})

    assert {:ok, binding} = SourceBinding.from_record(proof.record)

    assert {:ok, changeset} =
             document
             |> Document.changeset(%{content: "verified"})
             |> SourceBinding.put_changes(binding)

    saved = Repo.update!(changeset)

    assert {:ok, binding} = SourceBinding.from_document(saved)
    assert {:ok, direct} = SourceResolver.resolve(binding, context)
    assert {:ok, indexed} = SourceResolver.resolve(forged, context)
    assert indexed == direct

    key = {"document", to_string(saved.id)}
    resource = binding.resource

    assert {:ok, %{^key => ^direct, ^resource => ^direct}} =
             SourceResolver.resolve_many([forged, binding, forged], context)
  end

  test "policy Actions use the same verified target for unindexed Disk entries and indexed aliases",
       %{first: first, second: second, source_file: file, context: owner_context, opts: opts} do
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    context = %{actor: %{user_id: user.id}}
    target = %{resource_type: "storage_entry", resource_id: file.id, disk_config_id: first.id}
    folder = %{target | resource_id: file.parent_id}
    wrong_connector = %{target | disk_config_id: second.id}

    assert {:error, _} =
             Jido.Exec.run(Create, %{target: wrong_connector, classification_level: 5}, context)

    assert {:error, _} =
             Jido.Exec.run(Read, %{targets: [Map.delete(target, :disk_config_id)]}, context)

    assert {:error, rejected} =
             Jido.Exec.run(Create, %{target: folder, clearance_level: 4}, context)

    assert {:error, :unsupported_clearance} = Contract.error(rejected)

    assert {:ok, %{policy: %{classification_level: 4, clearance_level: nil}}} =
             Jido.Exec.run(Create, %{target: folder, classification_level: 4}, context)

    assert {:ok, %{policy: policy}} =
             Jido.Exec.run(Create, %{target: target, classification_level: 5}, context)

    assert {:ok, proof} = routed_proof(first, file.id, owner_context)
    assert {:ok, binding} = SourceBinding.from_record(proof.record)

    assert {:ok, document} =
             Document.insert_new(%{source: "data_source/disk/#{first.id}/#{file.id}"})

    assert {:ok, changeset} =
             document |> Document.changeset(%{}) |> SourceBinding.put_changes(binding)

    Repo.update!(changeset)

    indexed = %{resource_type: "document", resource_id: to_string(document.id)}

    assert {:ok, %{policies: [%{policy: ^policy}, %{policy: ^policy}]}} =
             Jido.Exec.run(Read, %{targets: [indexed, target]}, context)

    assert {:ok, %{target: %{resource_id: id}, policy: %{classification_level: 0}}} =
             Jido.Exec.run(
               Update,
               %{target: indexed, expected_version: 1, classification_level: 0},
               context
             )

    assert id == file.id

    refute Repo.get_by(ResourcePolicy,
             resource_type: "document",
             resource_id: to_string(document.id)
           )

    assert {:ok, _} =
             Storage.delete_document(
               %{"file_id" => file.id},
               Keyword.put(opts, :skip_permissions, true)
             )

    assert {:error, _} =
             Jido.Exec.run(
               Update,
               %{target: target, expected_version: 2, classification_level: 1},
               context
             )
  end

  test "two aliases of the same mounted source agree without choosing an arbitrary route", %{
    first: first,
    source_file: file,
    context: context
  } do
    alias_config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        provider: "disk",
        kind: "data_source",
        name: Ecto.UUID.generate(),
        settings: first.settings
      })
      |> Repo.insert!()

    first_binding = binding(first, file.id)
    alias_binding = binding(alias_config, file.id)
    ref = first_binding.resource

    assert {:ok, %{^ref => result}} =
             SourceResolver.resolve_many([first_binding, alias_binding], context)

    assert result.resource == ref
    alias_config |> ChannelConfig.changeset(%{enabled: false}) |> Repo.update!()

    assert {:error, {:channel_disabled, "disk"}} =
             SourceResolver.resolve_many([first_binding, alias_binding], context)
  end

  test "batch duplicates read the source policies and defaults once", %{
    first: first,
    source_file: file,
    context: context
  } do
    binding = binding(first, file.id)
    handler = {__MODULE__, make_ref()}
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:zaq, :repo, :query],
        fn _, _, metadata, pid ->
          if self() == pid and metadata.source in ["resource_policies", "system_configs"],
            do: send(pid, {:policy_query, metadata.source})
        end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, results} = SourceResolver.resolve_many(List.duplicate(binding, 20), context)
    assert map_size(results) == 1
    assert_received {:policy_query, "resource_policies"}
    assert_received {:policy_query, "system_configs"}
    refute_received {:policy_query, _}
  end

  test "malformed persisted defaults cannot silently become zero", %{
    first: first,
    source_file: file,
    context: context
  } do
    {:ok, _} = SystemConfig.set_config("system.confidentiality.clearance_level", "invalid")

    assert {:error, :invalid_confidentiality_defaults} =
             SourceResolver.resolve(binding(first, file.id), context)
  end

  test "legacy and incomplete signed records require refresh without trusting unsigned attributes",
       %{
         first: config,
         source_file: file,
         context: context
       } do
    assert {:ok, proof} = routed_proof(config, file.id, context)
    claims = proof.record |> Provenance.canonical_claims() |> Map.delete("source")

    secret =
      KeyGenerator.generate(
        ZaqWeb.Endpoint.config(:secret_key_base),
        "zaq.record.provenance"
      )

    legacy_signature =
      MessageVerifier.sign(Jason.encode!(%{"v" => 1, "claims" => claims}), secret)

    legacy = %{proof.record | provenance_ref: legacy_signature}
    assert {:error, :source_refresh_required} = SourceResolver.resolve(legacy, context)

    partial = %{proof.record | attributes: Map.delete(proof.record.attributes, "parent_revision")}
    assert {:ok, signed_partial} = Provenance.seal(partial)
    assert {:error, :source_refresh_required} = SourceResolver.resolve(signed_partial, context)
  end

  test "policy lookup chunks distinct ancestors across routes without truncating", %{
    first: config,
    opts: opts,
    context: context
  } do
    root = opts[:storage_config][:volumes]["docs"]

    bindings =
      for branch <- 1..10 do
        relative = Enum.join(["b#{branch}" | List.duplicate("d", 110)], "/")
        File.mkdir_p!(Path.join(root, relative))
        File.write!(Path.join(root, relative <> "/report.txt"), "proof")

        {:ok, file} =
          Storage.file_info(
            "docs",
            relative <> "/report.txt",
            Keyword.put(opts, :skip_permissions, true)
          )

        binding(config, file.id)
      end

    assert length(bindings) == 10
    handler = {__MODULE__, make_ref()}
    owner = self()

    :ok =
      :telemetry.attach(
        handler,
        [:zaq, :repo, :query],
        fn _, _, metadata, pid ->
          if self() == pid and metadata.source == "resource_policies",
            do: send(pid, {:policy_batch, metadata.params})
        end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, results} = SourceResolver.resolve_many(bindings, context)
    assert map_size(results) == 10
    assert_received {:policy_batch, first_params}
    assert_received {:policy_batch, second_params}
    assert policy_id_count(first_params) == 1000
    assert policy_id_count(second_params) > 100
    assert policy_id_count(second_params) <= 1000
    refute_received {:policy_batch, _}
  end

  @tag :database_ddl
  test "policy database failures are typed and a test-only savepoint restores the table", %{
    first: config,
    source_file: file,
    context: context
  } do
    binding = binding(config, file.id)
    original = Repo.aggregate(ResourcePolicy, :count)

    assert {:error, :verified_failure} =
             Repo.transaction(fn ->
               SQL.query!(Repo, "SAVEPOINT source_resolver_failure", [])

               SQL.query!(
                 Repo,
                 "ALTER TABLE resource_policies RENAME TO source_resolver_unavailable",
                 []
               )

               assert {:error, {:policy_database_error, %Postgrex.Error{}}} =
                        SourceResolver.resolve(binding, context)

               SQL.query!(Repo, "ROLLBACK TO SAVEPOINT source_resolver_failure", [])
               assert Repo.aggregate(ResourcePolicy, :count) == original
               Repo.rollback(:verified_failure)
             end)

    assert Repo.aggregate(ResourcePolicy, :count) == original
    assert {:ok, _} = SourceResolver.resolve(binding, context)
  end

  defp routed_proof(config, id, context) do
    Zaq.Event.new(
      %{provider: "disk", params: %{"config_id" => config.id, "file_id" => id}},
      :channels,
      opts: [
        action: :data_source_ancestry,
        confidential: true,
        skip_permissions: context.skip_permissions
      ]
    )
    |> Zaq.NodeRouter.dispatch()
    |> Map.fetch!(:response)
  end

  defp binding(config, id) do
    %SourceBinding{
      resource: {"storage_entry", id},
      provider: "disk",
      config_id: to_string(config.id),
      provider_record_id: id,
      kind: :file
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

  defp policy_id_count([_type, ids]) when is_list(ids), do: length(ids)
  defp policy_id_count([_type | ids]), do: length(ids)

  defp defaults(classification, clearance) do
    {:ok, _} =
      SystemConfig.set_config("system.confidentiality.classification_level", classification)

    {:ok, _} = SystemConfig.set_config("system.confidentiality.clearance_level", clearance)
  end
end
