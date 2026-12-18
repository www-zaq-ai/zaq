defmodule Zaq.ActionScheduleFixtures do
  @moduledoc false

  import Zaq.AccountsFixtures
  import Zaq.SystemConfigFixtures

  alias Zaq.Agent.ConfiguredAgent
  alias Zaq.Repo

  def scheduling_agent_fixture(tool_keys, attrs \\ %{}) do
    defaults = %{
      name: "Scheduling agent #{System.unique_integer([:positive])}",
      job: "Schedule actions",
      model: "test",
      credential_id: ai_credential_fixture().id,
      enabled_tool_keys: ["workflow.schedule_action" | tool_keys]
    }

    Repo.insert!(struct!(ConfiguredAgent, Map.merge(defaults, attrs)))
  end

  def scheduling_actor(agent, user \\ nil) do
    user = user || user_fixture(%{must_change_password: false})

    %{
      kind: :bo_user,
      subject: Integer.to_string(user.id),
      user_id: user.id,
      configured_agent_id: agent.id
    }
  end
end
