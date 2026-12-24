defmodule Zaq.Engine.ActionSchedulesTest do
  use Zaq.DataCase, async: true
  use Oban.Testing, repo: Zaq.Repo

  import Zaq.ActionScheduleFixtures

  alias Zaq.Accounts.People
  alias Zaq.Engine.ActionSchedules
  alias Zaq.Engine.ActionSchedules.Worker
  alias Zaq.Repo

  defmodule MissingValidateParamsAction do
    def schema, do: []
  end

  defmodule PassthroughAction do
    def schema, do: []

    def validate_params(params), do: {:ok, params}
  end

  defmodule MixedEnumAction do
    def schema, do: [mode: [type: {:in, [:auto, "manual"]}]]

    def validate_params(params), do: {:ok, params}
  end

  defmodule EnumAction do
    def schema, do: [mode: [type: {:in, [:auto, :manual]}]]

    def validate_params(params), do: {:ok, params}
  end

  defmodule JsonSchemaAction do
    use Jido.Action,
      name: "json_schema_schedule_action",
      schema: %{
        "type" => "object",
        "properties" => %{
          "message" => %{"type" => "string"},
          "retries" => %{"type" => "integer"}
        },
        "required" => ["message"]
      }

    @impl Jido.Action
    def run(params, _context), do: {:ok, params}
  end

  defmodule ProbeAction do
    use Jido.Action,
      name: "probe_schedule_action",
      schema: [probe: [type: :any, required: true]]

    @impl Jido.Action
    def run(%{probe: pid}, _context) do
      send(pid, :probe_ran)
      {:ok, %{}}
    end
  end

  defp future_datetime(seconds \\ 3_600), do: DateTime.add(DateTime.utc_now(), seconds, :second)
  defp arg(job, key), do: job.args[Atom.to_string(key)] || job.args[key]

  defp schedule_person_action(actor, person) do
    person_actor =
      actor
      |> Map.drop([:kind, :subject])
      |> Map.put(:person, %{
        id: person.id,
        full_name: person.full_name,
        team_ids: person.team_ids
      })

    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, job} =
               ActionSchedules.schedule_action(
                 %{
                   schedule_id: "person:#{System.unique_integer([:positive])}",
                   action_key: "general.encode_base64",
                   params: %{"data" => "hello"},
                   scheduled_at: future_datetime()
                 },
                 person_actor
               )

      Repo.get!(Oban.Job, job.id)
    end)
  end

  setup do
    agent =
      scheduling_agent_fixture([
        "basic.increment",
        "basic.decrement",
        "basic.log",
        "general.encode_base64"
      ])

    %{actor: scheduling_actor(agent)}
  end

  describe "schedule_action/2" do
    test "persists a minimal person identity and resolves its current data", %{actor: actor} do
      {:ok, first_team} = People.create_team(%{name: "Schedule first team"})
      {:ok, second_team} = People.create_team(%{name: "Schedule second team"})

      {:ok, person} =
        People.create_person(%{
          full_name: "Original",
          status: "active",
          team_ids: [first_team.id]
        })

      persisted = schedule_person_action(actor, person)
      assert persisted.args["actor"]["person"] == %{"id" => person.id}

      assert {:ok, _renamed} =
               People.update_person(person, %{
                 full_name: "Renamed",
                 team_ids: [second_team.id]
               })

      assert {:ok, Zaq.Agent.Tools.General.EncodeBase64, resolved_actor} =
               ActionSchedules.authorize_action("general.encode_base64", persisted.args["actor"])

      assert resolved_actor.person == %{
               id: person.id,
               full_name: "Renamed",
               team_ids: [second_team.id]
             }
    end

    test "cancels a scheduled action when its person no longer exists", %{actor: actor} do
      {:ok, person} = People.create_person(%{full_name: "Scheduled person", status: "active"})
      persisted = schedule_person_action(actor, person)

      assert {:ok, _deleted} = People.delete_person(person)
      assert perform_job(Worker, persisted.args) == {:cancel, {:error, :action_not_authorized}}
    end

    test "cancels a scheduled action when its person is inactive", %{actor: actor} do
      {:ok, person} = People.create_person(%{full_name: "Scheduled person", status: "active"})
      persisted = schedule_person_action(actor, person)

      assert {:ok, _inactive} = People.update_person(person, %{status: "inactive"})
      assert perform_job(Worker, persisted.args) == {:cancel, {:error, :action_not_authorized}}
    end

    test "rejects non-map schedule attributes", %{actor: actor} do
      assert {:error, :invalid_params} =
               ActionSchedules.schedule_action(
                 [
                   schedule_id: "invalid:attrs",
                   action_key: "general.encode_base64",
                   params: %{"data" => "hello"},
                   scheduled_at: future_datetime()
                 ],
                 actor
               )
    end

    test "creates a pending Oban job for a new schedule id", %{actor: actor} do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, job} =
                 ActionSchedules.schedule_action(
                   %{
                     schedule_id: "reminder:1",
                     action_key: "basic.increment",
                     params: %{value: 1},
                     scheduled_at: future_datetime()
                   },
                   actor
                 )

        assert job.worker == inspect(Worker)
        assert job.queue == "scheduled_actions"
        assert arg(job, :schedule_id) == "reminder:1"
        assert arg(job, :action_key) == "basic.increment"
        assert arg(job, :params) in [%{"value" => 1}, %{value: 1}]

        assert %Oban.Job{state: "scheduled"} = Repo.get!(Oban.Job, job.id)
        assert job.meta["owner_id"] == actor.user_id
      end)
    end

    test "updates an existing pending schedule by schedule id", %{actor: actor} do
      Oban.Testing.with_testing_mode(:manual, fn ->
        first_time = future_datetime(3_600)
        second_time = future_datetime(7_200)

        assert {:ok, first} =
                 ActionSchedules.schedule_action(
                   %{
                     schedule_id: "buffer:user-1",
                     action_key: "basic.increment",
                     params: %{value: 1},
                     scheduled_at: first_time
                   },
                   actor
                 )

        assert {:ok, second} =
                 ActionSchedules.schedule_action(
                   %{
                     schedule_id: "buffer:user-1",
                     action_key: "basic.decrement",
                     params: %{value: 5},
                     scheduled_at: second_time
                   },
                   actor
                 )

        assert second.id == first.id
        assert arg(second, :action_key) == "basic.decrement"
        assert arg(second, :params) in [%{"value" => 5}, %{value: 5}]
        assert DateTime.compare(second.scheduled_at, first.scheduled_at) == :gt

        assert [job] = all_enqueued(worker: Worker, args: %{schedule_id: "buffer:user-1"})
        assert job.id == first.id
        assert job.meta == first.meta
      end)
    end

    test "rejects unknown actions before enqueueing", %{actor: actor} do
      assert {:error, {:unknown_action, "nope.missing"}} =
               ActionSchedules.schedule_action(
                 %{
                   schedule_id: "bad:action",
                   action_key: "nope.missing",
                   params: %{},
                   scheduled_at: future_datetime()
                 },
                 actor
               )
    end

    test "rejects params that do not satisfy the target action schema", %{actor: actor} do
      assert {:error, _reason} =
               ActionSchedules.schedule_action(
                 %{
                   schedule_id: "bad:params",
                   action_key: "basic.increment",
                   params: %{},
                   scheduled_at: future_datetime()
                 },
                 actor
               )
    end

    test "stores validated params including target action defaults", %{actor: actor} do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, job} =
                 ActionSchedules.schedule_action(
                   %{
                     schedule_id: "log:default-level",
                     action_key: "basic.log",
                     params: %{message: "Hi in schedule"},
                     scheduled_at: future_datetime()
                   },
                   actor
                 )

        assert arg(job, :params) in [
                 %{"message" => "Hi in schedule", "level" => :info},
                 %{message: "Hi in schedule", level: :info}
               ]
      end)
    end

    test "rejects blank schedule id and action key" do
      base = %{
        schedule_id: "schedule:1",
        action_key: "basic.increment",
        params: %{value: 1},
        scheduled_at: future_datetime()
      }

      assert {:error, {:invalid_field, :schedule_id, :blank}} =
               ActionSchedules.schedule_action(Map.put(base, :schedule_id, "   "), nil)

      assert {:error, {:invalid_field, :action_key, :blank}} =
               ActionSchedules.schedule_action(%{base | action_key: "\n\t"}, nil)
    end

    test "rejects missing or non-string required string fields" do
      base = %{
        schedule_id: "schedule:1",
        action_key: "basic.increment",
        params: %{value: 1},
        scheduled_at: future_datetime()
      }

      assert {:error, {:invalid_field, :schedule_id, :required_string}} =
               ActionSchedules.schedule_action(Map.delete(base, :schedule_id), nil)

      assert {:error, {:invalid_field, :action_key, :required_string}} =
               ActionSchedules.schedule_action(Map.put(base, :action_key, :basic_increment), nil)
    end

    test "rejects params that are missing or not a map" do
      base = %{
        schedule_id: "schedule:1",
        action_key: "basic.increment",
        scheduled_at: future_datetime()
      }

      assert {:error, {:invalid_field, :params, :required_map}} =
               ActionSchedules.schedule_action(base, nil)

      assert {:error, {:invalid_field, :params, :required_map}} =
               ActionSchedules.schedule_action(Map.put(base, :params, value: 1), nil)
    end

    test "rejects scheduled_at that is missing or not a DateTime" do
      base = %{schedule_id: "schedule:1", action_key: "basic.increment", params: %{value: 1}}

      assert {:error, {:invalid_field, :scheduled_at, :required_utc_datetime}} =
               ActionSchedules.schedule_action(base, nil)

      assert {:error, {:invalid_field, :scheduled_at, :required_utc_datetime}} =
               ActionSchedules.schedule_action(
                 Map.put(base, :scheduled_at, DateTime.to_iso8601(future_datetime())),
                 nil
               )
    end

    test "rehydrates JSONB string enum values before target validation" do
      assert {:ok, %{message: "Hi in schedule", level: :info}} =
               ActionSchedules.validate_action_params(Jido.Tools.Basic.Log, %{
                 "message" => "Hi in schedule",
                 "level" => "info"
               })
    end

    test "rejects non-UTC and past datetimes" do
      non_utc = %{future_datetime() | time_zone: "Europe/Paris", utc_offset: 3_600}
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      base = %{schedule_id: "bad:time", action_key: "basic.increment", params: %{value: 1}}

      assert {:error, {:invalid_field, :scheduled_at, :must_be_utc}} =
               ActionSchedules.schedule_action(Map.put(base, :scheduled_at, non_utc), nil)

      assert {:error, {:invalid_field, :scheduled_at, :must_be_future}} =
               ActionSchedules.schedule_action(Map.put(base, :scheduled_at, past), nil)
    end
  end

  describe "authorize_action/2" do
    test "returns unknown_action for non-binary action keys" do
      assert {:error, {:unknown_action, :not_binary}} =
               ActionSchedules.authorize_action(:not_binary, nil)

      assert {:error, {:unknown_action, 123}} = ActionSchedules.authorize_action(123, nil)
    end

    test "does not expose workflow updates through generic scheduling" do
      assert {:error, {:unknown_action, "workflow.update"}} =
               ActionSchedules.authorize_action("workflow.update", nil)
    end
  end

  describe "validate_action_params/2" do
    test "wraps unloaded modules as invalid actions" do
      module = Zaq.Engine.ActionSchedulesTest.DoesNotExist

      assert {:error, {:invalid_action, ^module, _reason}} =
               ActionSchedules.validate_action_params(module, %{})
    end

    test "rejects loaded modules missing validate_params/1" do
      assert {:error, {:invalid_action, MissingValidateParamsAction, :missing_validate_params}} =
               ActionSchedules.validate_action_params(MissingValidateParamsAction, %{})
    end

    test "preserves params with non-atom and non-binary keys" do
      assert {:ok, %{1 => "one"}} =
               ActionSchedules.validate_action_params(PassthroughAction, %{1 => "one"})
    end

    test "leaves values unchanged for unknown atom keys without schema opts" do
      assert {:ok, %{extra: "value"}} =
               ActionSchedules.validate_action_params(PassthroughAction, %{extra: "value"})
    end

    test "does not coerce enum strings when matching allowed value is not an atom" do
      assert {:ok, %{mode: "manual"}} =
               ActionSchedules.validate_action_params(MixedEnumAction, %{"mode" => "manual"})
    end

    test "leaves non-binary enum values unchanged" do
      assert {:ok, %{mode: :auto}} =
               ActionSchedules.validate_action_params(EnumAction, %{mode: :auto})
    end
  end

  describe "schema-agnostic action params (Nimble, Zoi, JSON Schema)" do
    test "schedules a registered Zoi action and runs it from the persisted JSON args", %{
      actor: actor
    } do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:ok, job} =
                 ActionSchedules.schedule_action(
                   %{
                     schedule_id: "zoi:base64",
                     action_key: "general.encode_base64",
                     params: %{"data" => "hello"},
                     scheduled_at: future_datetime()
                   },
                   actor
                 )

        persisted = Zaq.Repo.get!(Oban.Job, job.id)

        assert %{"data" => "hello", "variant" => "standard", "padding" => true} =
                 persisted.args["params"]

        assert {:ok, %{encoded: "aGVsbG8="}} = perform_job(Worker, persisted.args)
      end)
    end

    test "rejects invalid Zoi params with an error and no job", %{actor: actor} do
      Oban.Testing.with_testing_mode(:manual, fn ->
        assert {:error, _} =
                 ActionSchedules.schedule_action(
                   %{
                     schedule_id: "zoi:invalid",
                     action_key: "general.encode_base64",
                     params: %{"data" => 123},
                     scheduled_at: future_datetime()
                   },
                   actor
                 )

        refute_enqueued(worker: Worker, args: %{schedule_id: "zoi:invalid"})
      end)
    end

    test "validate_action_params/2 normalizes Zoi, JSON Schema and Nimble params without raising" do
      assert {:ok, %{data: "hello", variant: "standard", padding: true}} =
               ActionSchedules.validate_action_params(Zaq.Agent.Tools.General.EncodeBase64, %{
                 "data" => "hello"
               })

      assert {:error, _} =
               ActionSchedules.validate_action_params(Zaq.Agent.Tools.General.EncodeBase64, %{
                 "data" => "x",
                 "variant" => "rot13"
               })

      assert {:ok, %{message: "hi", retries: 2}} =
               ActionSchedules.validate_action_params(JsonSchemaAction, %{
                 "message" => "hi",
                 "retries" => 2
               })

      assert {:ok, %{level: :info}} =
               ActionSchedules.validate_action_params(Jido.Tools.Basic.Log, %{
                 "message" => "m",
                 "level" => "info"
               })
    end

    test "validate_action_params/2 never executes the action" do
      assert {:ok, %{probe: pid}} =
               ActionSchedules.validate_action_params(ProbeAction, %{"probe" => self()})

      assert pid == self()
      refute_received :probe_ran
    end
  end
end
