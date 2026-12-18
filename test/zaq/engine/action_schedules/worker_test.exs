defmodule Zaq.Engine.ActionSchedules.WorkerTest do
  use Zaq.DataCase, async: true
  use Oban.Testing, repo: Zaq.Repo

  import Zaq.ActionScheduleFixtures

  alias Zaq.Engine.ActionSchedules.Worker

  setup do
    agent = scheduling_agent_fixture(["basic.increment", "basic.log", "general.encode_base64"])
    %{actor: scheduling_actor(agent)}
  end

  test "executes the registered action through Jido.Exec", %{actor: actor} do
    assert {:ok, %{value: 2}} =
             perform_job(Worker, %{
               schedule_id: "run:increment",
               action_key: "basic.increment",
               actor: actor,
               params: %{"value" => 1}
             })
  end

  test "executes JSONB-round-tripped enum defaults for basic.log", %{actor: actor} do
    assert {:ok, %{level: :info, message: "Hi in schedule"}} =
             perform_job(Worker, %{
               schedule_id: "run:log",
               action_key: "basic.log",
               actor: actor,
               params: %{"message" => "Hi in schedule", "level" => "info"}
             })
  end

  test "cancels jobs for actions that are no longer registered", %{actor: actor} do
    assert {:cancel, {:error, {:unknown_action, "missing.action"}}} =
             perform_job(Worker, %{
               schedule_id: "run:missing",
               action_key: "missing.action",
               actor: actor,
               params: %{}
             })
  end

  test "returns validation errors for registered actions with invalid params", %{actor: actor} do
    assert {:error, %Jido.Action.Error.InvalidInputError{} = error} =
             perform_job(Worker, %{
               schedule_id: "run:invalid-increment",
               action_key: "basic.increment",
               actor: actor,
               params: %{}
             })

    assert error.message =~ "Invalid parameters for Action"
    assert error.message =~ "required :value option not found"
  end

  test "cancels malformed jobs with non-map params", %{actor: actor} do
    assert {:cancel, {:error, {:invalid_params, "run:malformed"}}} =
             perform_job(Worker, %{
               schedule_id: "run:malformed",
               action_key: "basic.increment",
               actor: actor,
               params: ["value", 1]
             })
  end

  test "cancels malformed jobs missing action args" do
    assert {:cancel, {:error, {:invalid_params, "run:missing-action-args"}}} =
             Worker.perform(%Oban.Job{
               args: %{"schedule_id" => "run:missing-action-args"}
             })
  end

  test "cancels jobs missing a schedule ID", %{actor: actor} do
    assert {:cancel, {:error, {:invalid_params, nil}}} =
             Worker.perform(%Oban.Job{
               args: %{
                 "action_key" => "basic.increment",
                 "actor" => actor,
                 "params" => %{"value" => 1}
               }
             })
  end

  test "executes a Zoi-schema action from string-keyed persisted params with defaults", %{
    actor: actor
  } do
    assert {:ok, %{encoded: "aGVsbG8="}} =
             perform_job(Worker, %{
               schedule_id: "run:zoi",
               action_key: "general.encode_base64",
               actor: actor,
               params: %{"data" => "hello"}
             })
  end

  test "returns validation errors for invalid Zoi params instead of raising", %{actor: actor} do
    assert {:error, _} =
             perform_job(Worker, %{
               schedule_id: "run:zoi-invalid",
               action_key: "general.encode_base64",
               actor: actor,
               params: %{"data" => 123}
             })
  end
end
