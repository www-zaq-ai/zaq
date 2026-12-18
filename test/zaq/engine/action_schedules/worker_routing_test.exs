defmodule Zaq.Engine.ActionSchedules.WorkerRoutingTest do
  use Zaq.DataCase, async: false

  import Zaq.ActionScheduleFixtures

  alias Zaq.Engine.ActionSchedules.Worker

  setup do
    agent = scheduling_agent_fixture(["basic.increment"])
    actor = scheduling_actor(agent)
    {:ok, actor: actor}
  end

  test "propagates transient authorization unavailability for Oban retry", %{actor: actor} do
    engine_supervisor = Process.whereis(Zaq.Engine.Supervisor)
    agent_supervisor = Process.whereis(Zaq.Agent.Supervisor)

    assert is_pid(engine_supervisor)
    assert is_pid(agent_supervisor)
    assert Node.list() == []

    job = %Oban.Job{
      args: %{
        "schedule_id" => "run:agent-unavailable",
        "action_key" => "basic.increment",
        "actor" => actor,
        "params" => %{"value" => 1}
      }
    }

    on_exit(fn -> restore_agent_supervisor(agent_supervisor) end)
    assert Process.unregister(Zaq.Agent.Supervisor)

    try do
      assert {:error, {:service_unavailable, :agent}} =
               Worker.perform(job)
    after
      restore_agent_supervisor(agent_supervisor)
    end

    assert Process.whereis(Zaq.Agent.Supervisor) == agent_supervisor
  end

  defp restore_agent_supervisor(pid) do
    case Process.whereis(Zaq.Agent.Supervisor) do
      nil -> Process.register(pid, Zaq.Agent.Supervisor)
      ^pid -> :ok
      _replacement -> :ok
    end
  end
end
