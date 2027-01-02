defmodule Zaq.Accounts.PeoplePermissionsConcurrencyTest do
  # Separate connections must observe committed data. Serialize this narrow suite
  # so its global grant cannot enter another test's default-deny snapshot.
  use ExUnit.Case, async: false
  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Accounts.{People, PeoplePermissions}
  alias Zaq.Repo

  test "concurrent grants converge and opposing desired writes retain uniqueness" do
    Sandbox.unboxed_run(Repo, fn ->
      everyone_id = People.everyone_team().id

      restore_everyone_access? =
        Enum.any?(PeoplePermissions.list_grants(), fn grant ->
          grant.scope_id == everyone_id and grant.permission == "access_profile"
        end)

      if restore_everyone_access? do
        assert {:ok, 1} = PeoplePermissions.revoke(:everyone, :access_profile)
      end

      {:ok, team} =
        People.create_team(%{name: "Permission race #{System.unique_integer([:positive])}"})

      try do
        for scope <- [:everyone, {:team, team.id}] do
          [first, second] =
            race(
              fn -> PeoplePermissions.grant(scope, :access_profile) end,
              fn -> PeoplePermissions.grant(scope, :access_profile) end
            )

          assert {:ok, a} = first
          assert {:ok, b} = second
          assert a.id == b.id
          assert a.inserted_at == b.inserted_at

          results =
            race(
              fn -> PeoplePermissions.grant(scope, :access_profile) end,
              fn -> PeoplePermissions.revoke(scope, :access_profile) end
            )

          assert Enum.all?(results, &match?({:ok, _}, &1))
          assert {:ok, _} = PeoplePermissions.grant(scope, :access_profile)
          assert {:ok, 1} = PeoplePermissions.revoke(scope, :access_profile)
          assert {:ok, 0} = PeoplePermissions.revoke(scope, :access_profile)
        end
      after
        PeoplePermissions.revoke(:everyone, :access_profile)

        if restore_everyone_access? do
          PeoplePermissions.grant(:everyone, :access_profile)
        end

        People.delete_team(team)
      end
    end)
  end

  test "concurrent external grants converge and replacements do not mix definitions" do
    Sandbox.unboxed_run(Repo, fn ->
      read = %{
        key: "gateway.database.read",
        label: "Read",
        description: "Read data",
        category: "Database",
        display_order: 0,
        available: true
      }

      register = %{read | key: "gateway.database.register"}

      try do
        assert {:ok, [_]} = PeoplePermissions.replace_external_definitions([read])

        [first, second] =
          race(
            fn -> PeoplePermissions.grant_external(:everyone, read.key) end,
            fn -> PeoplePermissions.grant_external(:everyone, read.key) end
          )

        assert {:ok, grant} = first
        assert {:ok, same} = second
        assert grant.id == same.id

        results =
          race(
            fn -> PeoplePermissions.replace_external_definitions([read]) end,
            fn -> PeoplePermissions.replace_external_definitions([register]) end
          )

        assert Enum.all?(results, &match?({:ok, [_]}, &1))
        assert [%{key: key}] = PeoplePermissions.list_external_definitions()
        assert key in [read.key, register.key]
      after
        PeoplePermissions.replace_external_definitions([])
      end
    end)
  end

  defp race(left, right) do
    parent = self()

    tasks =
      Enum.map([left, right], fn operation ->
        Task.async(fn -> run_race(parent, operation) end)
      end)

    for task <- tasks do
      pid = task.pid
      assert_receive {:ready, ^pid}, 5_000
    end

    for task <- tasks, do: send(task.pid, :go)
    Enum.map(tasks, &Task.await(&1, 10_000))
  end

  defp await_race(parent, operation) do
    send(parent, {:ready, self()})

    receive do
      :go -> operation.()
    after
      5_000 -> flunk("race was not released")
    end
  end

  defp run_race(parent, operation) do
    Sandbox.unboxed_run(Repo, fn -> await_race(parent, operation) end)
  end
end
