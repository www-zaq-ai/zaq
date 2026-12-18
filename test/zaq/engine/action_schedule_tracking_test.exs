defmodule Zaq.Engine.ActionScheduleTrackingTest do
  use Zaq.DataCase, async: true
  use Oban.Testing, repo: Zaq.Repo
  use ExUnitProperties

  import Zaq.AccountsFixtures
  import Zaq.ActionScheduleFixtures

  alias Zaq.Agent.Skill
  alias Zaq.Agent.Tools.General.GetJobStatus
  alias Zaq.Engine.ActionSchedules
  alias Zaq.Engine.ActionSchedules.Worker

  setup do
    agent = scheduling_agent_fixture(["basic.increment", "basic.get_job_status"])
    %{agent: agent, actor: scheduling_actor(agent)}
  end

  test "an ungranted tool cannot be scheduled or replace a pending job", %{actor: actor} do
    attrs = schedule_attrs("grants")
    ungranted = %{attrs | action_key: "basic.decrement", scheduled_at: later(attrs)}

    assert {:error, :action_not_authorized} = ActionSchedules.schedule_action(ungranted, actor)
    refute_enqueued(worker: Worker, args: %{schedule_id: "grants"})

    assert {:ok, job} = ActionSchedules.schedule_action(attrs, actor)
    original = Repo.get!(Oban.Job, job.id)
    assert {:error, :action_not_authorized} = ActionSchedules.schedule_action(ungranted, actor)
    assert Repo.get!(Oban.Job, job.id) == original
  end

  test "only the owner can replace a pending job; the owner and super admin can read it",
       %{agent: agent, actor: actor} do
    attrs = schedule_attrs("owner")
    other_actor = scheduling_actor(agent)
    admin = super_admin_fixture(%{must_change_password: false})
    admin_actor = scheduling_actor(agent, admin)

    assert {:ok, job} = ActionSchedules.schedule_action(attrs, actor)

    assert job.meta == %{
             "tracking_version" => 1,
             "root_job_id" => job.id,
             "owner_id" => actor.user_id,
             "children_sealed" => true,
             "step" => "scheduled_action"
           }

    id = job.id
    assert {:ok, %{root_job_id: ^id, total: 1, terminal: false}} = status(job, actor)
    assert {:ok, %{root_job_id: ^id}} = status(job, admin_actor)
    assert {:error, :job_not_found} = status(job, other_actor)

    original = Repo.get!(Oban.Job, id)
    replacement = %{attrs | params: %{value: 20}, scheduled_at: later(attrs)}

    assert {:error, :schedule_not_owned} =
             ActionSchedules.schedule_action(replacement, other_actor)

    assert {:error, :schedule_not_owned} =
             ActionSchedules.schedule_action(replacement, admin_actor)

    assert Repo.get!(Oban.Job, id) == original

    assert {:ok, %{id: ^id, meta: meta}} = ActionSchedules.schedule_action(replacement, actor)
    assert meta == original.meta
    assert Repo.get!(Oban.Job, id).args["params"] == %{"value" => 20}
  end

  property "absent or malformed identity never authorizes scheduling", %{actor: actor} do
    attrs = schedule_attrs("identity")

    check all(invalid_id <- one_of([integer(-100..0), string(:alphanumeric), constant(nil)])) do
      assert {:error, :action_not_authorized} =
               ActionSchedules.schedule_action(attrs, %{actor | configured_agent_id: invalid_id})
    end

    for key <- [:configured_agent_id, :user_id] do
      assert {:error, :action_not_authorized} =
               ActionSchedules.schedule_action(attrs, Map.delete(actor, key))
    end

    refute_enqueued(worker: Worker, args: %{schedule_id: "identity"})
  end

  test "an active skill supplies a grant at enqueue and execution" do
    skill =
      Repo.insert!(%Skill{
        name: "scheduled-increment",
        description: "Increment a number",
        body: "Increment a number",
        provided_tool_keys: ["basic.increment"]
      })

    actor = scheduling_actor(scheduling_agent_fixture([], %{enabled_skill_ids: [skill.id]}))
    assert {:ok, job} = ActionSchedules.schedule_action(schedule_attrs("skill"), actor)
    assert {:ok, %{value: 2}} = Worker.perform(Repo.get!(Oban.Job, job.id))

    Repo.update!(Ecto.Changeset.change(skill, active: false))

    assert {:cancel, {:error, :action_not_authorized}} =
             Worker.perform(Repo.get!(Oban.Job, job.id))
  end

  test "the target receives the restored requesting actor", %{actor: actor} do
    assert {:ok, root} = ActionSchedules.schedule_action(schedule_attrs("owned-root"), actor)
    attrs = schedule_attrs("read-root", "basic.get_job_status", %{root_job_id: root.id})
    assert {:ok, job} = ActionSchedules.schedule_action(attrs, actor)

    root_id = root.id
    assert {:ok, %{root_job_id: ^root_id}} = Worker.perform(Repo.get!(Oban.Job, job.id))
  end

  test "revoked access cancels permanently and reports a terminal unsuccessful job", %{
    agent: agent,
    actor: actor
  } do
    assert {:ok, job} = ActionSchedules.schedule_action(schedule_attrs("revoked"), actor)
    Repo.update!(Ecto.Changeset.change(agent, enabled_tool_keys: ["workflow.schedule_action"]))

    Oban.drain_queue(queue: :scheduled_actions, with_scheduled: true)
    assert {:ok, snapshot} = status(job, actor)

    assert %{terminal: true, successful: false, details: [%{state: "cancelled", attempt: 1}]} =
             snapshot
  end

  test "deactivating or removing the agent prevents execution", %{agent: agent, actor: actor} do
    assert {:ok, job} = ActionSchedules.schedule_action(schedule_attrs("deleted"), actor)
    persisted = Repo.get!(Oban.Job, job.id)
    inactive = Repo.update!(Ecto.Changeset.change(agent, active: false))

    assert {:cancel, {:error, :action_not_authorized}} = Worker.perform(persisted)

    Repo.delete!(inactive)
    assert {:cancel, {:error, :action_not_authorized}} = Worker.perform(persisted)
  end

  test "completed and discarded standalone jobs report their terminal status", %{actor: actor} do
    assert {:ok, success} = ActionSchedules.schedule_action(schedule_attrs("completed"), actor)

    failing =
      schedule_attrs("discarded", "basic.get_job_status", %{
        root_job_id: 9_223_372_036_854_775_807
      })

    assert {:ok, failure} = ActionSchedules.schedule_action(failing, actor)
    Repo.update!(Ecto.Changeset.change(failure, max_attempts: 1))
    Oban.drain_queue(queue: :scheduled_actions, with_scheduled: true)

    assert {:ok, %{terminal: true, successful: true, details: []}} = status(success, actor)

    assert {:ok, %{details: [%{state: "completed", step: "scheduled_action"}]}} =
             status(success, actor, true)

    assert {:ok, %{terminal: true, successful: false, details: [%{state: "discarded"}]}} =
             status(failure, actor)
  end

  test "an old job cannot run or be claimed; a fresh schedule can reuse its identifier", %{
    actor: actor
  } do
    attrs = schedule_attrs("old")

    legacy =
      %{schedule_id: attrs.schedule_id, action_key: attrs.action_key, params: attrs.params}
      |> Worker.new(scheduled_at: attrs.scheduled_at)
      |> Oban.insert!()

    original = Repo.get!(Oban.Job, legacy.id)
    assert {:error, :job_not_found} = status(original, actor)
    assert {:cancel, _} = Worker.perform(original)

    assert {:ok, job} = ActionSchedules.schedule_action(attrs, actor)
    assert job.id != legacy.id
    assert Repo.get!(Oban.Job, legacy.id) == original
  end

  defp schedule_attrs(id, key \\ "basic.increment", params \\ %{value: 1}) do
    %{
      schedule_id: id,
      action_key: key,
      params: params,
      scheduled_at: DateTime.add(DateTime.utc_now(), 3_600, :second)
    }
  end

  defp later(attrs), do: DateTime.add(attrs.scheduled_at, 60, :second)

  defp status(job, actor, include_completed \\ false) do
    GetJobStatus.run(
      %{"root_job_id" => job.id, "include_completed" => include_completed},
      %{actor: actor}
    )
  end
end
