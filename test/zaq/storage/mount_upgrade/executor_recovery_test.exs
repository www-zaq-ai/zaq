defmodule Zaq.Storage.MountUpgrade.ExecutorRecoveryTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Accounts.People
  alias Zaq.Engine.ChannelConfig
  alias Zaq.Engine.Notifications.{AdminReport, NotificationLog}
  alias Zaq.Permissions.ResourcePermission
  alias Zaq.Repo
  alias Zaq.Storage.{EntryCatalog, Mount}
  alias Zaq.Storage.MountUpgrade.{Executor, Run}

  setup do
    root = Path.join(System.tmp_dir!(), "cutover-recovery-#{Ecto.UUID.generate()}")
    for path <- ["one", "two", "clean"], do: File.mkdir_p!(Path.join(root, path))
    ambiguous = "ambiguous-#{Ecto.UUID.generate()}"
    clean = "clean-#{Ecto.UUID.generate()}"

    opts = [
      skip_permissions: true,
      offline: true,
      writers_stopped: true,
      backup_confirmed: true,
      deliver: false,
      storage_config: [base_path: root]
    ]

    fixture =
      Sandbox.unboxed_run(Repo, fn ->
        assert {:error, :not_found} = Run.fetch(skip_permissions: true)

        configs =
          for volumes <- [
                [%{"name" => ambiguous, "path" => "one"}, %{"name" => clean, "path" => "clean"}],
                [%{"name" => ambiguous, "path" => "two"}]
              ] do
            %ChannelConfig{}
            |> ChannelConfig.changeset(%{
              provider: "disk",
              kind: "data_source",
              name: Ecto.UUID.generate(),
              settings: %{"volumes" => volumes}
            })
            |> Repo.insert!()
          end

        {:ok, source} = EntryCatalog.ensure(ambiguous, "old.md", :file)
        {:ok, kept} = EntryCatalog.ensure(clean, "keep.md", :file)
        {:ok, person} = People.create_person(%{full_name: "Crash recovery reader"})

        grant =
          %ResourcePermission{}
          |> ResourcePermission.changeset(%{
            resource_type: "storage_entry",
            resource_id: source.id,
            person_id: person.id,
            access_rights: ["read"]
          })
          |> Repo.insert!()

        {:ok, preview} = Executor.preview(opts)

        %{
          configs: configs,
          source: source,
          kept: kept,
          person: person,
          grant: grant,
          preview: preview
        }
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        runs =
          Repo.all(from r in Run, where: r.snapshot_fingerprint == ^fixture.preview.fingerprint)

        report_ids = Enum.map(runs, & &1.admin_report_id) |> Enum.reject(&is_nil/1)
        Repo.delete_all(from l in NotificationLog, where: l.admin_report_id in ^report_ids)

        Repo.delete_all(
          from r in Run, where: r.snapshot_fingerprint == ^fixture.preview.fingerprint
        )

        Repo.delete_all(from r in AdminReport, where: r.id in ^report_ids)
        entries = Repo.all(from e in EntryCatalog, where: e.volume in ^[ambiguous, clean])
        ids = Enum.map(entries, & &1.id)
        mount_ids = Enum.map(entries, & &1.mount_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

        Repo.delete_all(
          from p in ResourcePermission,
            where: p.resource_type == "storage_entry" and p.resource_id in ^ids
        )

        Repo.delete_all(from e in EntryCatalog, where: e.id in ^ids)
        Repo.delete_all(from m in Mount, where: m.id in ^mount_ids)
        config_ids = Enum.map(fixture.configs, & &1.id)
        Repo.delete_all(from c in ChannelConfig, where: c.id in ^config_ids)
        Repo.delete!(fixture.person)
      end)

      File.rm_rf!(root)
    end)

    Map.merge(fixture, %{opts: opts})
  end

  test "real concurrent executors commit one result and exact retry never repeats cleanup",
       context do
    results =
      for _runner <- 1..4 do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Executor.execute(context.preview.fingerprint, context.opts)
          end)
        end)
      end
      |> Enum.map(&Task.await(&1, 15_000))

    assert Enum.all?(results, fn
             {:ok, _} -> true
             {:error, :upgrade_in_progress} -> true
             _ -> false
           end)

    successes = for {:ok, result} <- results, do: result
    assert Enum.count(successes, &(not &1.replayed?)) == 1
    assert length(Enum.uniq(Enum.map(successes, & &1.run.id))) == 1

    Sandbox.unboxed_run(Repo, fn ->
      assert Repo.get(ResourcePermission, context.grant.id) == nil
      assert {:ok, replay} = Executor.execute(context.preview.fingerprint, context.opts)
      assert replay.replayed?
      assert Repo.aggregate(Run, :count) == 1

      assert Repo.aggregate(
               from(r in AdminReport, where: r.id == ^replay.run.admin_report_id),
               :count
             ) == 1
    end)
  end

  test "process death before outer commit rolls back bindings, grants and intent and permits exact retry",
       context do
    parent = self()

    worker =
      spawn(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Repo.transaction(fn ->
            {:ok, result} = Executor.execute(context.preview.fingerprint, context.opts)
            send(parent, {:before_commit, self(), result.run.id})

            receive do
              :finish -> :ok
            end
          end)
        end)
      end)

    monitor = Process.monitor(worker)
    assert_receive {:before_commit, ^worker, run_id}, 10_000
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 5_000

    Sandbox.unboxed_run(Repo, fn ->
      Repo.transaction(fn ->
        Repo.query!("LOCK TABLE storage_mount_upgrade_runs IN ACCESS EXCLUSIVE MODE")
      end)

      refute Repo.get(Run, run_id)
      assert Repo.get!(ResourcePermission, context.grant.id)
      assert EntryCatalog.by_id(context.kept.id).mount_id == nil
      assert Repo.aggregate(AdminReport, :count) == 0
      assert {:ok, result} = Executor.execute(context.preview.fingerprint, context.opts)
      refute result.replayed?
    end)
  end

  test "process death after commit preserves original report and retry publishes without a rescan",
       context do
    parent = self()

    worker =
      spawn(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          {:ok, result} =
            Repo.transaction(fn ->
              {:ok, result} = Executor.execute(context.preview.fingerprint, context.opts)
              assert result.publication == :deferred_until_commit
              result
            end)

          send(parent, {:after_commit, self(), result.run.id})

          receive do
            :finish -> :ok
          end
        end)
      end)

    monitor = Process.monitor(worker)
    assert_receive {:after_commit, ^worker, run_id}, 10_000
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 5_000

    Sandbox.unboxed_run(Repo, fn ->
      run = Repo.get!(Run, run_id)
      assert Repo.get!(AdminReport, run.admin_report_id).status == "pending"
      assert Repo.get(ResourcePermission, context.grant.id) == nil
      assert {:ok, replay} = Executor.execute(context.preview.fingerprint, context.opts)
      assert replay.replayed?
      assert replay.run.id == run_id
      assert replay.run.facts["counts"]["storage_grant_count"] == 1
      assert Repo.get!(AdminReport, run.admin_report_id).body == context.preview.body
    end)
  end
end
