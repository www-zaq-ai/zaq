defmodule Zaq.Storage.MountUpgrade.CutoverTransactionTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Repo
  alias Zaq.Storage.MountUpgrade.CutoverTransaction

  @opts [skip_permissions: true, offline: true, writers_stopped: true, backup_confirmed: true]

  test "held cutover excludes competing runners and config/grant inserts on separate connections" do
    Sandbox.unboxed_run(Repo, fn ->
      parent = self()

      task =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            CutoverTransaction.run(@opts, fn ->
              send(parent, {:locked, self()})

              receive do
                :release -> :finished
              after
                10_000 -> Repo.rollback(:release_timeout)
              end
            end)
          end)
        end)

      assert_receive {:locked, owner}, 5_000

      try do
        assert {:error, :upgrade_in_progress} =
                 CutoverTransaction.run(@opts, fn -> flunk("must not enter") end)

        for table <- ["channel_configs", "resource_permissions"] do
          assert {:error, %Postgrex.Error{postgres: %{code: :lock_not_available}}} =
                   Repo.transaction(fn ->
                     Repo.query!("SELECT set_config('lock_timeout', '50ms', true)")
                     {:error, error} = Repo.query("INSERT INTO #{table} DEFAULT VALUES")
                     Repo.rollback(error)
                   end)
        end
      after
        send(owner, :release)
      end

      assert {:ok, :finished} = Task.await(task, 15_000)
    end)
  end

  test "a pre-existing SQL writer produces bounded lock refusal with no callback execution" do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.transaction(fn ->
        Repo.query!("LOCK TABLE channel_configs IN ROW EXCLUSIVE MODE")

        task =
          Task.async(fn ->
            Sandbox.unboxed_run(Repo, fn ->
              CutoverTransaction.run(Keyword.put(@opts, :lock_timeout, 50), fn ->
                flunk("must not enter")
              end)
            end)
          end)

        assert {:error, :maintenance_lock_timeout} = Task.await(task, 5_000)
      end)
    end)
  end
end
