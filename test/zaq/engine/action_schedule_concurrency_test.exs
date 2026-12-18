defmodule Zaq.Engine.ActionScheduleConcurrencyTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  import Zaq.AccountsFixtures
  import Zaq.ActionScheduleFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Zaq.Accounts.Role
  alias Zaq.Engine.ActionSchedules
  alias Zaq.Engine.Connect.Credential
  alias Zaq.Repo
  alias Zaq.System, as: ZaqSystem
  alias Zaq.System.AIProviderCredential

  test "concurrent first writers cannot both create or claim a pending schedule" do
    schedule_id = "schedule-race:#{Ecto.UUID.generate()}"

    {agent, users} =
      Sandbox.unboxed_run(Repo, fn ->
        agent = scheduling_agent_fixture(["basic.increment"])
        users = Enum.map(1..2, fn _ -> user_fixture(%{must_change_password: false}) end)
        {agent, users}
      end)

    jobs = from(job in Oban.Job, where: fragment("?->>'schedule_id' = ?", job.args, ^schedule_id))

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.delete_all(jobs)
        Repo.delete!(agent)
        credential = Repo.get!(AIProviderCredential, agent.credential_id)
        assert {:ok, _deleted} = ZaqSystem.delete_ai_provider_credential(credential)

        for user <- users do
          Repo.delete!(user)
          Repo.delete!(Repo.get!(Role, user.role_id))
        end

        refute Repo.exists?(
                 from c in Credential, where: c.id == ^credential.connect_credential_id
               )
      end)
    end)

    owner = self()

    tasks =
      for user <- users do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(owner, {:writer_ready, self()})

            receive do
              :schedule ->
                ActionSchedules.schedule_action(
                  %{
                    schedule_id: schedule_id,
                    action_key: "basic.increment",
                    params: %{value: user.id},
                    scheduled_at: DateTime.add(DateTime.utc_now(), 3_600)
                  },
                  scheduling_actor(agent, user)
                )
            after
              5_000 -> flunk("writer was not released")
            end
          end)
        end)
      end

    for %Task{pid: pid} <- tasks do
      assert_receive {:writer_ready, ^pid}, 5_000
    end

    Enum.each(tasks, &send(&1.pid, :schedule))

    assert [{:error, :schedule_not_owned}, {:ok, winner}] =
             tasks |> Task.await_many() |> Enum.sort()

    assert [persisted] = Sandbox.unboxed_run(Repo, fn -> Repo.all(jobs) end)
    assert persisted.id == winner.id
    assert persisted.args["params"]["value"] == persisted.meta["owner_id"]
  end
end
