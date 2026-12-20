defmodule Zaq.Storage.SourceMovePolicyTest do
  use Zaq.DataCase, async: true

  alias Zaq.Accounts
  alias Zaq.Accounts.People
  alias Zaq.AccountsFixtures
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Event
  alias Zaq.NodeRouter
  alias Zaq.Permissions
  alias Zaq.Permissions.ResourcePolicy
  alias Zaq.Storage
  alias Zaq.Storage.{EntryCatalog, Mount, StorageEntry, VolumeConfig}

  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    File.mkdir_p!(Path.join(root, "docs/incoming/folder"))
    File.mkdir_p!(Path.join(root, "docs/outgoing"))
    File.write!(Path.join(root, "docs/incoming/folder/report.md"), "Source bytes")

    config =
      %ChannelConfig{}
      |> ChannelConfig.changeset(%{
        name: Ecto.UUID.generate(),
        provider: "disk",
        kind: "data_source",
        enabled: true,
        settings: %{"volumes" => [%{"name" => "docs", "path" => "docs"}]}
      })
      |> Repo.insert!()

    {:ok, opts} = VolumeConfig.opts_for_channel_config(config, storage_config: [base_path: root])
    opts = Keyword.put(opts, :config_id, config.id)
    {:ok, incoming} = Storage.file_info("docs", "incoming", opts)
    {:ok, folder} = Storage.file_info("docs", "incoming/folder", opts)
    {:ok, report} = Storage.file_info("docs", "incoming/folder/report.md", opts)
    {:ok, outgoing} = Storage.file_info("docs", "outgoing", opts)

    %{
      opts: opts,
      root: root,
      incoming: incoming,
      outgoing: outgoing,
      folder: folder,
      report: report
    }
  end

  for field <- [:classification_level, :clearance_level] do
    @field field
    test "a source ACL cannot authorize a move that changes #{@field}", ctx do
      policy(ctx.folder.id, %{@field => 1})
      policy(ctx.outgoing.id, %{@field => 2})
      opts = source_writer(ctx.report.id, ctx.outgoing.id, ctx.opts)
      entry = EntryCatalog.by_id(ctx.report.id)

      assert {:error, :unauthorized} =
               Storage.update_document(move_request(ctx.report, ctx.outgoing), opts)

      assert EntryCatalog.by_id(ctx.report.id) == entry
      assert File.read!(Path.join(ctx.root, "docs/incoming/folder/report.md")) == "Source bytes"
      refute File.exists?(Path.join(ctx.root, "docs/outgoing/report.md"))
    end
  end

  test "explicit zero in both fields keeps a move policy-neutral and preserves the resource",
       ctx do
    policy(ctx.folder.id, %{classification_level: 1, clearance_level: 2})
    policy(ctx.outgoing.id, %{classification_level: 3, clearance_level: 4})
    override = policy(ctx.report.id, %{classification_level: 0, clearance_level: 0})
    opts = source_writer(ctx.report.id, ctx.outgoing.id, ctx.opts)

    assert {:ok, %{entry: moved}} =
             Storage.update_document(move_request(ctx.report, ctx.outgoing), opts)

    assert moved.id == ctx.report.id
    assert moved.parent_id == ctx.outgoing.id
    assert Repo.get!(ResourcePolicy, override.id) == override
    assert File.read!(Path.join(ctx.root, "docs/outgoing/report.md")) == "Source bytes"
  end

  test "a policy-changing directory move reloads BO authority and preserves child ancestry",
       ctx do
    policy(ctx.incoming.id, %{classification_level: 1})
    policy(ctx.outgoing.id, %{classification_level: 2})
    role = AccountsFixtures.role_fixture(%{meta: %{"permissions" => ["edit_resource_policies"]}})
    user = AccountsFixtures.user_fixture(%{role: role, must_change_password: false})
    opts = Keyword.merge(ctx.opts, actor: %{user_id: user.id}, skip_permissions: true)
    request = move_request(ctx.folder, ctx.outgoing)

    assert {:ok, role} = Accounts.update_role(role, %{meta: %{}})
    assert {:error, :unauthorized} = Storage.update_document(request, opts)
    assert EntryCatalog.by_id(ctx.folder.id).parent_id == ctx.incoming.id
    refute File.exists?(Path.join(ctx.root, "docs/outgoing/folder"))

    assert {:ok, _role} =
             Accounts.update_role(role, %{meta: %{"permissions" => ["edit_resource_policies"]}})

    assert {:ok, %{entry: moved}} = Storage.update_document(request, opts)
    assert moved.id == ctx.folder.id
    assert {:ok, ancestry} = Storage.source_ancestry(ctx.report.id, opts)

    assert [{"storage_entry", moved.id}, {"storage_entry", ctx.outgoing.id}] ==
             Enum.take(ancestry.ancestors, 2)

    assert File.read!(Path.join(ctx.root, "docs/outgoing/folder/report.md")) == "Source bytes"
  end

  test "a denied move does not leave a catalog entry for a new destination path", ctx do
    directory = "outgoing/unregistered"
    File.mkdir!(Path.join([ctx.root, "docs", directory]))
    policy(ctx.outgoing.id, %{clearance_level: 2})
    opts = source_writer(ctx.report.id, ctx.outgoing.id, ctx.opts)
    mount = Repo.get!(Mount, ctx.outgoing.mount_id)

    refute EntryCatalog.get_active(mount, directory)

    assert {:error, :unauthorized} =
             Storage.update_document(
               %{"file_id" => ctx.report.id, "path" => "docs/#{directory}"},
               opts
             )

    refute EntryCatalog.get_active(mount, directory)
    refute File.exists?(Path.join([ctx.root, "docs", directory, "report.md"]))
  end

  test "a path-based move takes policy authority only from the event actor", ctx do
    policy(ctx.outgoing.id, %{classification_level: 2})
    user = AccountsFixtures.super_admin_fixture(%{must_change_password: false})
    actor = %{user_id: user.id}

    request = %{
      volume: "docs",
      old_path: "incoming/folder/report.md",
      new_path: "outgoing/report.md"
    }

    options = Keyword.merge(ctx.opts, action: :rename_entry, skip_permissions: true, actor: actor)
    event = Event.new(request, :storage, opts: options)
    assert %Event{response: {:error, :unauthorized}} = NodeRouter.dispatch(event)

    event = Event.new(request, :storage, opts: options, actor: actor)
    assert %Event{response: :ok} = NodeRouter.dispatch(event)
    assert EntryCatalog.by_id(ctx.report.id).parent_id == ctx.outgoing.id
  end

  test "a path-based rename checks the physical destination's policy", ctx do
    policy(ctx.outgoing.id, %{classification_level: 2})

    File.ln_s!(
      "../../outgoing/report.md",
      Path.join(ctx.root, "docs/incoming/folder/shortcut.md")
    )

    assert {:error, :unauthorized} =
             Storage.rename_entry(
               "docs",
               "incoming/folder/report.md",
               "incoming/folder/shortcut.md",
               Keyword.put(ctx.opts, :skip_permissions, true)
             )

    refute File.exists?(Path.join(ctx.root, "docs/outgoing/report.md"))
    assert EntryCatalog.by_id(ctx.report.id).parent_id == ctx.folder.id
  end

  test "recreating a deleted path does not take the previous entry's policy", ctx do
    override = policy(ctx.report.id, %{classification_level: 5})
    opts = Keyword.put(ctx.opts, :skip_permissions, true)

    assert {:ok, _} = Storage.delete_document(%{"file_id" => ctx.report.id}, opts)
    assert {:error, :not_found} = Storage.source_ancestry(ctx.report.id, opts)

    assert {:ok, _} = Storage.save_file("docs", "incoming/folder/report.md", "replacement", opts)
    assert {:ok, replacement} = Storage.file_info("docs", "incoming/folder/report.md", opts)
    refute replacement.id == ctx.report.id
    assert {:ok, nil} = Zaq.ResourcePolicies.fetch({"storage_entry", replacement.id})
    assert Repo.get!(ResourcePolicy, override.id) == override
  end

  defp move_request(source, destination),
    do: %{"file_id" => source.id, "parent_id" => destination.id}

  defp source_writer(source_id, destination_id, opts) do
    {:ok, person} = People.create_person(%{full_name: "Source writer"})

    {:ok, _grant} =
      Permissions.grant(%StorageEntry{id: source_id}, %{
        person_id: person.id,
        access_rights: ["update"]
      })

    {:ok, _grant} =
      Permissions.grant(%StorageEntry{id: destination_id}, %{
        person_id: person.id,
        access_rights: ["write"]
      })

    Keyword.put(opts, :actor, %{person_id: person.id})
  end

  defp policy(id, levels) do
    %ResourcePolicy{}
    |> ResourcePolicy.changeset(
      Map.merge(levels, %{resource_type: "storage_entry", resource_id: id})
    )
    |> Repo.insert!()
  end
end
